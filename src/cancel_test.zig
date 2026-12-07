//! Tests for KHU-28: the XPS close-path hang, cancellation and deadlines
//! (cancel.zig), and the strict PDF-only open.
//!
//! The cancellation tests run MuPDF on `testing.TrackingAllocator` over
//! `std.testing.allocator`, so anything MuPDF fails to free when a call is
//! stopped half-way fails the test as a leak.

const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const c = @import("c.zig");
const Error = @import("error.zig").Error;
const Context = @import("context.zig").Context;
const document = @import("document.zig");
const Document = document.Document;
const Page = document.Page;
const CancelToken = @import("cancel.zig").CancelToken;
const Watchdog = @import("cancel.zig").Watchdog;
const batch = @import("batch.zig");
const support = @import("testing.zig");

/// 4 pages that each take practically forever to interpret
/// (scripts/repro/make_slow_pdf_fixture.py).
const slow_pdf_path = "tests/fixtures/slow/nested_forms.pdf";
/// `Data="Z 10,10 L ..."`: the KHU-28 reproducer.
const xps_loop_path = "tests/fixtures/malformed_xps_closepath_loop.xps";
/// One per XPS patch (scripts/repro/make_xps_hang_fixtures.py): upstream
/// MuPDF 1.28.6 does not come back from interpreting any of these pages.
const xps_stall_fixtures = [_][]const u8{
    xps_loop_path, // patches/mupdf/0001
    "tests/fixtures/malformed_xps_glyph_indices_loop.xps", // 0002
    "tests/fixtures/malformed_xps_gradient_repeats.xps", // 0003
    "tests/fixtures/malformed_xps_tile_grid_overflow.xps", // 0004
};
/// Valid PDFs that stall upstream's renderer inside one stroke
/// (scripts/repro/make_rasteriser_stall_fixtures.py; patches 0005 and 0006).
const stroke_stall_fixtures = [_][]const u8{
    "tests/fixtures/slow/stroke_dash_huge_line.pdf",
    "tests/fixtures/slow/stroke_dash_squashed_axis.pdf",
    "tests/fixtures/slow/stroke_round_join_huge_width.pdf",
};

/// Upper bound for "returned promptly". The deadlines below are 20 to 50 ms;
/// without them the calls would run for years.
const prompt_ns: u64 = 5 * std.time.ns_per_s;

fn readFile(path: []const u8) ![]u8 {
    return std.fs.cwd().readFileAlloc(testing.allocator, path, 64 << 20);
}

/// A context whose MuPDF allocations are leak-checked, with a token attached
/// that can be made to fire at an exact allocation.
const Harness = struct {
    tracking: support.TrackingAllocator,
    ctx: Context,
    token: CancelToken,
    /// Fire `token` when the allocation count reaches this (0 = never).
    trip_at: usize,

    /// In place: the allocator, context and token must not move.
    fn init(self: *Harness) !void {
        self.tracking = support.TrackingAllocator.init(testing.allocator);
        self.token = .{};
        self.trip_at = 0;
        self.tracking.on_alloc = onAlloc;
        self.tracking.on_alloc_ctx = self;
        self.ctx = try Context.initWithOptions(self.tracking.fzAlloc(), null, 32 << 20);
        c.c.fz_set_warning_callback(self.ctx.ptr, null, null);
        c.c.fz_set_error_callback(self.ctx.ptr, null, null);
        self.ctx.setCancelToken(&self.token);
    }

    /// Fails the test if MuPDF still holds memory once the context is gone.
    fn deinit(self: *Harness) !void {
        self.ctx.deinit();
        try testing.expectEqual(@as(usize, 0), self.tracking.live_blocks);
        try testing.expectEqual(@as(usize, 0), self.tracking.live_bytes);
    }

    fn onAlloc(user: ?*anyopaque, allocations: usize) void {
        const self: *Harness = @ptrCast(@alignCast(user.?));
        if (self.trip_at != 0 and allocations == self.trip_at) self.token.cancel();
    }
};

/// Every call a `CancelToken` is documented to stop.
const Op = enum {
    text,
    text_pymupdf,
    words,
    textbox,
    search,
    to_pixmap,
    render,
    has_drawings,
    count_drawings,
    count_images,
    image_info,
};

/// `hashPixmap` of the page in "ordinary dashes and round joins" at scale 2,
/// rendered by a `-Dmupdf-patches=false` build.
const ordinary_strokes_hash: u64 = 14390445738570639174;

fn hashBytes(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

fn hashPixmap(pix: *document.Pixmap) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const w: usize = @intCast(pix.width());
    const h: usize = @intCast(pix.height());
    const n: usize = @intCast(pix.components());
    const stride: usize = @intCast(pix.stride());
    const samples = pix.samples();
    for (0..h) |row| hasher.update(samples[row * stride ..][0 .. w * n]);
    return hasher.final();
}

/// Run `op` and reduce its result to one number, so that runs can be compared.
fn runOp(op: Op, page: *Page) Error!u64 {
    const alloc = testing.allocator;
    switch (op) {
        .text => {
            const text = try page.getText(alloc);
            defer alloc.free(text);
            return hashBytes(text);
        },
        .text_pymupdf => {
            const text = try page.getTextAs(.text_pymupdf, alloc, document.TextOptions.pymupdf);
            defer alloc.free(text);
            return hashBytes(text);
        },
        .words => {
            var words = try page.getWords(alloc, .{ .annots = true });
            defer words.deinit();
            var hasher = std.hash.Wyhash.init(0);
            for (words.words) |w| hasher.update(w.text);
            return hasher.final();
        },
        .textbox => {
            const text = try page.getTextbox(.{ .x0 = 0, .y0 = 0, .x1 = 300, .y1 = 400 }, alloc);
            defer alloc.free(text);
            return hashBytes(text);
        },
        .search => {
            const hits = try page.search("e", alloc);
            defer alloc.free(hits);
            return hits.len;
        },
        .to_pixmap => {
            var pix = try page.toPixmap(0.5, 0);
            defer pix.deinit();
            return hashPixmap(&pix);
        },
        .render => {
            var pix = try page.render(.{ .dpi = 36, .colorspace = .gray, .annots = false });
            defer pix.deinit();
            return hashPixmap(&pix);
        },
        .has_drawings => return @intFromBool(try page.hasDrawings()),
        .count_drawings => return try page.countDrawings(),
        .count_images => return try page.countImages(),
        .image_info => {
            var list = try page.getImageInfo(alloc, .{ .hashes = true });
            defer list.deinit();
            var hasher = std.hash.Wyhash.init(0);
            for (list.items) |item| {
                hasher.update(std.mem.asBytes(&item.width));
                hasher.update(std.mem.asBytes(&item.height));
                hasher.update(item.cs_name);
                if (item.digest) |d| hasher.update(&d);
            }
            return hasher.final() +% list.items.len;
        },
    }
}

fn expectSame(want: Error!u64, got: Error!u64) !void {
    if (want) |w| {
        try testing.expectEqual(w, try got);
    } else |e| {
        try testing.expectError(e, got);
    }
}

// ============================================================================
// XPS close-path loop (patches/mupdf/0001)
// ============================================================================

/// Run everything that interprets the page. Reaching the end is the test.
fn exerciseXps(data: []const u8) !void {
    var ctx = try Context.init();
    defer ctx.deinit();
    c.c.fz_set_warning_callback(ctx.ptr, null, null);
    c.c.fz_set_error_callback(ctx.ptr, null, null);
    // Declared as PDF, as an upload would be: MuPDF opens it as XPS anyway.
    var doc = try Document.openFromMemory(&ctx, data, "application/pdf");
    defer doc.deinit();
    try testing.expect(!doc.isPdf());
    try testing.expectEqual(@as(i32, 1), try doc.pageCount());
    var page = try doc.loadPage(0);
    defer page.deinit();
    inline for (comptime std.enums.values(Op)) |op| {
        _ = runOp(op, &page) catch {};
    }
}

test "XPS: a number after close-path no longer loops forever (the KHU-28 reproducer)" {
    // An unpatched MuPDF never returns from this page.
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    const data = try readFile(xps_loop_path);
    defer testing.allocator.free(data);
    try exerciseXps(data);
}

test "XPS: every page that stalled upstream MuPDF is now processed promptly" {
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    for (xps_stall_fixtures) |path| {
        const data = try readFile(path);
        defer testing.allocator.free(data);
        var timer = try std.time.Timer.start();
        try exerciseXps(data);
        try testing.expect(timer.read() < prompt_ns);
    }
}

test "XPS: unparsable glyph indices are skipped and the text survives" {
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    const cases = [_][]const u8{ "x", "5x", ",x", ",1,x", "(1:1)x;3", "1,2,3,4", ";;x;;", "?", "1;x;2", "(", "(x", " ", "1 2" };
    for (cases) |indices| {
        const page_xml = try std.fmt.allocPrint(testing.allocator, "<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" Width=\"200\" Height=\"100\" xml:lang=\"en\"><Glyphs FontUri=\"/font.ttf\" FontRenderingEmSize=\"12\" OriginX=\"10\" OriginY=\"20\" UnicodeString=\"AB\" Indices=\"{s}\" Fill=\"#000000\"/></FixedPage>", .{indices});
        defer testing.allocator.free(page_xml);
        const data = try support.xpsDocument(testing.allocator, page_xml);
        defer testing.allocator.free(data);
        try exerciseXps(data);

        var ctx = try Context.init();
        defer ctx.deinit();
        c.c.fz_set_warning_callback(ctx.ptr, null, null);
        c.c.fz_set_error_callback(ctx.ptr, null, null);
        var doc = try Document.openFromMemory(&ctx, data, ".xps");
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();
        const text = try page.getText(testing.allocator);
        defer testing.allocator.free(text);
        // The characters still come from UnicodeString.
        try testing.expect(std.mem.indexOf(u8, text, "A") != null);
    }
}

test "renderer: strokes that stalled upstream MuPDF render promptly" {
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    for (stroke_stall_fixtures) |path| {
        var ctx = try Context.init();
        defer ctx.deinit();
        var doc = try Document.open(&ctx, path);
        defer doc.deinit();
        try testing.expect(doc.isPdf());
        var page = try doc.loadPage(0);
        defer page.deinit();

        var timer = try std.time.Timer.start();
        var pix = try page.toPixmap(1, 0);
        defer pix.deinit();
        try testing.expectEqual(@as(i32, 200), pix.width());
        try testing.expectEqual(@as(i32, 100), pix.height());
        var gray = try page.render(.{ .dpi = 144, .colorspace = .gray });
        gray.deinit();
        try testing.expect(timer.read() < prompt_ns);
        // The other page operations never rasterise strokes.
        try testing.expect(try page.hasDrawings());
        try testing.expectEqual(@as(usize, 1), try page.countDrawings());
    }
}

test "renderer: a dashed stroke whose lengths are not finite still ends" {
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    // An infinite scale on the canvas: the dasher's lengths become infinite
    // and its loop would never see the end of the segment (patch 0005).
    const page_xml =
        "<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" Width=\"200\" Height=\"100\" xml:lang=\"en\">" ++
        "<Canvas RenderTransform=\"-Infinity,0,0,1,0,0\">" ++
        "<Path Stroke=\"#000000\" StrokeDashArray=\"25.531\" RenderTransform=\"1,0,103,1,0,0\"><Path.Data><PathGeometry>" ++
        "<PathFigure StartPoint=\"0,0\"><PolyQuadraticBezierSegment Points=\"137,-1000000 2e19,107.337\"/></PathFigure>" ++
        "</PathGeometry></Path.Data></Path></Canvas></FixedPage>";
    const data = try support.xpsDocument(testing.allocator, page_xml);
    defer testing.allocator.free(data);

    var timer = try std.time.Timer.start();
    try exerciseXps(data);
    // Negative dash lengths, which XPS lets through, must end too.
    const negative = try support.xpsDocument(testing.allocator, "<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" Width=\"200\" Height=\"100\" xml:lang=\"en\">" ++
        "<Path Data=\"M 0,0 L 150,80 C 1e30,0 0,1e30 20,20\" Stroke=\"#000000\" StrokeDashArray=\"-14 1 145 -1e30 2e30\"/></FixedPage>");
    defer testing.allocator.free(negative);
    try exerciseXps(negative);
    try testing.expect(timer.read() < 4 * prompt_ns);
}

test "renderer: ordinary dashes and round joins are drawn as before" {
    // Reference pixels from an unpatched MuPDF 1.28.6: the patches only act
    // on lengths and widths far outside anything a page can show.
    const content =
        "[6 4] 0 d 2 w 10 20 m 190 20 l S " ++ // dashed line
        "[1 3 5] 2 d 1 w 10 40 m 60 60 110 20 190 40 c S " ++ // odd dash list on a curve
        "[] 0 d 8 w 1 j 1 J 20 90 m 60 60 l 100 90 l S " ++ // round joins and caps
        "[3 3] 0 d 4 w 1 j 120 90 m 150 60 l 180 90 l S"; // dashed, round joins
    const pdf = try std.fmt.allocPrint(testing.allocator, "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << >> >>\nendobj\n4 0 obj\n<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\ntrailer\n<< /Root 1 0 R >>\n", .{ content.len, content });
    defer testing.allocator.free(pdf);

    var ctx = try Context.init();
    defer ctx.deinit();
    c.c.fz_set_warning_callback(ctx.ptr, null, null);
    c.c.fz_set_error_callback(ctx.ptr, null, null);
    var doc = try Document.openPdfFromMemory(&ctx, pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    var pix = try page.toPixmap(2, 0);
    defer pix.deinit();
    try testing.expectEqual(ordinary_strokes_hash, hashPixmap(&pix));
}

test "XPS: malformed abbreviated path geometry always terminates" {
    if (!build_options.mupdf_patches) return error.SkipZigTest;

    const cases = [_][]const u8{
        // numbers after close-path, in every position
        "Z 10,10 L 190,10 190,90 10,90 Z",
        "z 1",
        "Z 1 2 3 4 5 6 7 8 9",
        "M 10,10 L 190,10 Z 5 5 5 L 20,20 Z",
        "M 10,10 L 190,10 z 5,5 z 6,6 Z 7",
        "M 1 1 Z -1 +2 .5 1e3",
        "F 1 Z 1 M 2 2 L 3 3 Z 4",
        // too few arguments, repeated and at the end
        "M", "M 1", "L 1", "C 1 2 3 4 5", "A 1 2 3 4 5 6", "S 1 2 3", "Q 1", "H", "V", "F",
        "M 1 1 L 2 2 3", "M 1 1 C 1 2 3 4 5 6 7 8 9 10 11", "M 1 1 A 5 5 0 1 1 9 9 5 5 0",
        // numbers before any command, unknown commands, junk
        "1 2 3", "10,10 Z", "X 1 2 3", "X", "Y Z 1 X 2", "M 1 1 X 2 2 L 3 3", "e", "E 1", "1e5 Z 2e5",
        "", " ", ",,,", "Z", "z z z", "ZZZZ1", "+", "-", ".", "+-.",
        // every command followed by a close-path and a number
        "M 1 1 Z 2", "M 1 1 L 2 2 Z 3", "M 1 1 H 5 Z 3", "M 1 1 V 5 Z 3", "M 1 1 C 1 2 3 4 5 6 Z 7",
        "M 1 1 S 1 2 3 4 Z 5", "M 1 1 Q 1 2 3 4 Z 5", "M 1 1 A 5 5 0 1 1 9 9 Z 5",
        "m 1 1 l 2 2 z 3 h 4 z 5 v 6 z 7 c 1 2 3 4 5 6 z 8 s 1 2 3 4 z 9 q 1 2 3 4 z 1 a 5 5 0 1 1 9 9 z 2",
    };
    for (cases) |path_data| {
        const data = try support.xpsWithPathData(testing.allocator, path_data);
        defer testing.allocator.free(data);
        try exerciseXps(data);
    }
}

test "XPS: the patch leaves valid path data alone" {
    // The rectangle of tests/fixtures/formats/sample.xps, and the same shape
    // with a stray number after the final close-path (now skipped).
    var hashes: [2]u64 = undefined;
    const cases = [_][]const u8{ "M 10,10 L 190,10 190,90 10,90 Z", "M 10,10 L 190,10 190,90 10,90 Z 5" };
    for (cases, 0..) |path_data, i| {
        if (i == 1 and !build_options.mupdf_patches) return error.SkipZigTest;
        const data = try support.xpsWithPathData(testing.allocator, path_data);
        defer testing.allocator.free(data);

        var ctx = try Context.init();
        defer ctx.deinit();
        c.c.fz_set_warning_callback(ctx.ptr, null, null);
        var doc = try Document.openFromMemory(&ctx, data, ".xps");
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();
        try testing.expect(try page.hasDrawings());
        // Fill and stroke of the same path: one drawing, as PyMuPDF counts.
        try testing.expectEqual(@as(usize, 1), try page.countDrawings());
        var pix = try page.toPixmap(1, 0);
        defer pix.deinit();
        // The middle of the rectangle is filled red.
        const stride: usize = @intCast(pix.stride());
        const px = pix.samples()[50 * stride + 100 * 3 ..][0..3];
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, px);
        hashes[i] = hashPixmap(&pix);
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}

// ============================================================================
// CancelToken
// ============================================================================

test "CancelToken: a fired token fails every page operation, and reset restores them" {
    var h: Harness = undefined;
    try h.init();
    {
        var doc = try Document.open(&h.ctx, "tests/fixtures/image_info.pdf");
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();

        var baseline: [std.enums.values(Op).len]Error!u64 = undefined;
        inline for (comptime std.enums.values(Op), 0..) |op, i| baseline[i] = runOp(op, &page);

        const Fire = struct { fire: *const fn (*CancelToken) void, want: Error };
        for ([_]Fire{
            .{ .fire = CancelToken.cancel, .want = Error.Aborted },
            .{ .fire = CancelToken.expire, .want = Error.Timeout },
        }) |f| {
            f.fire(&h.token);
            try testing.expectEqual(@as(?Error, f.want), h.token.err());
            try testing.expectError(f.want, h.token.check());
            inline for (comptime std.enums.values(Op)) |op| {
                try testing.expectError(f.want, runOp(op, &page));
            }
            // Calls MuPDF cannot interrupt refuse to start.
            try testing.expectError(f.want, doc.loadPage(0));
            try testing.expectError(f.want, page.getImages(testing.allocator));
            try testing.expectError(f.want, doc.extractImage(testing.allocator, 1));
            try testing.expectError(f.want, page.getImageInfo(testing.allocator, .{ .xrefs = true }));

            // The first reason sticks until reset.
            h.token.cancel();
            h.token.expire();
            try testing.expectEqual(@as(?Error, f.want), h.token.err());

            h.token.reset();
            try testing.expectEqual(CancelToken.State.active, h.token.state());
            inline for (comptime std.enums.values(Op), 0..) |op, i| {
                try expectSame(baseline[i], runOp(op, &page));
            }
            var again = try doc.loadPage(0);
            again.deinit();
        }
    }
    try h.deinit();
}

test "CancelToken: an attached but idle token changes no result" {
    const files = [_][]const u8{
        "tests/fixtures/text_sample.pdf",
        "tests/fixtures/drawings_sample.pdf",
        "tests/fixtures/image_info.pdf",
        "tests/fixtures/form_sample.pdf",
        "tests/fixtures/formats/sample.xps",
        "tests/fixtures/formats/sample.svg",
    };
    for (files) |path| {
        var ctx = try Context.init();
        defer ctx.deinit();
        var doc = try Document.open(&ctx, path);
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();

        var token = CancelToken{};
        inline for (comptime std.enums.values(Op)) |op| {
            ctx.setCancelToken(null);
            const plain = runOp(op, &page);
            ctx.setCancelToken(&token);
            try testing.expect(ctx.cancelToken() == &token);
            try expectSame(plain, runOp(op, &page));
            try testing.expectEqual(CancelToken.State.active, token.state());
        }
    }
}

test "CancelToken: hasDrawings stopping at the first path does not cancel later calls" {
    var h: Harness = undefined;
    try h.init();
    {
        var doc = try Document.open(&h.ctx, "tests/fixtures/drawings_sample.pdf");
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();

        const text_before = runOp(.text, &page);
        try testing.expect(try page.hasDrawings());
        // hasDrawings ends its run through the same cookie: it must hand the
        // token back untouched.
        try testing.expectEqual(CancelToken.State.active, h.token.state());
        try testing.expectEqual(@as(c_int, 0), h.token.raw.cookie.abort);
        try expectSame(text_before, runOp(.text, &page));
        try testing.expect((try page.countDrawings()) > 0);

        // A token that fired stays fired through hasDrawings.
        h.token.cancel();
        try testing.expectError(Error.Aborted, page.hasDrawings());
        try testing.expectEqual(@as(c_int, 1), h.token.raw.cookie.abort);
        h.token.reset();
        try testing.expect(try page.hasDrawings());
    }
    try h.deinit();
}

test "CancelToken: aborting at any point inside an operation leaks nothing and leaves the page usable" {
    const files = [_][]const u8{
        "tests/fixtures/text_sample.pdf",
        "tests/fixtures/drawings_sample.pdf",
        "tests/fixtures/image_info.pdf",
        "tests/fixtures/form_sample.pdf",
        "tests/fixtures/formats/sample.xps",
    };
    var aborted_total: usize = 0;
    var aborted_by_op = [_]usize{0} ** std.enums.values(Op).len;

    for (files) |path| {
        var h: Harness = undefined;
        try h.init();
        {
            var doc = try Document.open(&h.ctx, path);
            defer doc.deinit();
            var page = try doc.loadPage(0);
            defer page.deinit();

            inline for (comptime std.enums.values(Op), 0..) |op, op_index| {
                // Twice: the first run fills MuPDF's font and glyph caches.
                _ = runOp(op, &page) catch {};
                const before = h.tracking.allocations;
                const baseline = runOp(op, &page);
                const allocs = h.tracking.allocations - before;

                // Cancel at the k-th allocation of the call, for every k (or
                // about 80 evenly spread ones on allocation-heavy calls).
                const step = @max(1, allocs / 80);
                var k: usize = 1;
                while (k <= allocs) : (k += step) {
                    h.trip_at = h.tracking.allocations + k;
                    const got = runOp(op, &page);
                    h.trip_at = 0;

                    if (h.token.isCancelled()) {
                        // Stopped, or it fired too late to matter (after the
                        // last cookie poll): never a partial result.
                        if (got) |value| {
                            try testing.expectEqual(try baseline, value);
                        } else |e| {
                            if (e != Error.Aborted) try expectSame(baseline, got);
                            if (e == Error.Aborted) {
                                aborted_total += 1;
                                aborted_by_op[op_index] += 1;
                            }
                        }
                        h.token.reset();
                        // The same page object carries on as if nothing happened.
                        try expectSame(baseline, runOp(op, &page));
                    } else {
                        try expectSame(baseline, got);
                    }
                }
            }
        }
        try h.deinit();
    }

    // The sweep really did stop calls half-way, for every operation.
    try testing.expect(aborted_total > 200);
    for (aborted_by_op) |n| try testing.expect(n > 0);
}

test "CancelToken: link fires children with the parent's reason" {
    var parent = CancelToken{};
    var a = CancelToken{};
    var b = CancelToken{};
    var late = CancelToken{};
    parent.link(&a);
    parent.link(&b);
    parent.unlink(&a);

    parent.expire();
    try testing.expectEqual(CancelToken.State.active, a.state());
    try testing.expectEqual(CancelToken.State.timed_out, b.state());
    try testing.expectEqual(@as(c_int, 1), b.raw.cookie.abort);

    // Linking to a token that already fired fires at once.
    parent.link(&late);
    try testing.expectEqual(CancelToken.State.timed_out, late.state());

    parent.unlink(&b);
    parent.unlink(&late);
    parent.unlink(&late); // not linked: no-op
    try testing.expect(parent.first_child == null);
}

test "CancelToken: a cloned context does not inherit the token" {
    var base = try Context.initThreadSafe();
    defer base.deinit();
    var token = CancelToken{};
    base.setCancelToken(&token);
    var clone = try base.clone();
    defer clone.deinit();
    try testing.expect(base.cancelToken() == &token);
    try testing.expect(clone.cancelToken() == null);
    base.setCancelToken(null);
    try testing.expect(base.cancelToken() == null);
}

// ============================================================================
// Deadlines
// ============================================================================

test "Watchdog: arm, disarm, re-arm and stop" {
    var dog = Watchdog{};
    try dog.start();

    var slow = CancelToken{};
    var fast = CancelToken{};
    var disarmed = CancelToken{};
    dog.arm(&slow, 60 * std.time.ns_per_s);
    dog.arm(&disarmed, 20 * std.time.ns_per_ms);
    dog.disarm(&disarmed);
    dog.arm(&fast, 60 * std.time.ns_per_s);
    dog.arm(&fast, 10 * std.time.ns_per_ms); // replaces the deadline

    var timer = try std.time.Timer.start();
    while (!fast.isCancelled() and timer.read() < prompt_ns) std.Thread.sleep(std.time.ns_per_ms);
    try testing.expectEqual(CancelToken.State.timed_out, fast.state());
    try testing.expect(!fast.armed);

    std.Thread.sleep(40 * std.time.ns_per_ms);
    try testing.expectEqual(CancelToken.State.active, disarmed.state());
    try testing.expectEqual(CancelToken.State.active, slow.state());
    try testing.expect(slow.armed);

    // A fired token can be reset and armed again.
    fast.reset();
    dog.arm(&fast, 5 * std.time.ns_per_ms);
    timer.reset();
    while (!fast.isCancelled() and timer.read() < prompt_ns) std.Thread.sleep(std.time.ns_per_ms);
    try testing.expectEqual(CancelToken.State.timed_out, fast.state());

    dog.stop(); // `slow` is still armed: left alone
    try testing.expectEqual(CancelToken.State.active, slow.state());
    try testing.expect(!slow.armed);
    dog.stop(); // idempotent
}

test "Watchdog: a deadline stops every operation on a page that would run forever" {
    var h: Harness = undefined;
    try h.init();
    var dog = Watchdog{};
    try dog.start();
    defer dog.stop();
    {
        var doc = try Document.open(&h.ctx, slow_pdf_path);
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();

        inline for (comptime std.enums.values(Op)) |op| {
            // Stops at the first path, which this page reaches at once.
            if (op != .has_drawings) {
                var timer = try std.time.Timer.start();
                dog.arm(&h.token, 20 * std.time.ns_per_ms);
                const got = runOp(op, &page);
                dog.disarm(&h.token);
                try testing.expectError(Error.Timeout, got);
                try testing.expect(timer.read() < prompt_ns);
                h.token.reset();
            }
        }

        // Page, document and context are all still good.
        try testing.expect(try page.hasDrawings());
        try testing.expectEqual(@as(i32, 4), try doc.pageCount());
        var other = try Document.open(&h.ctx, "tests/fixtures/text_sample.pdf");
        defer other.deinit();
        var other_page = try other.loadPage(0);
        defer other_page.deinit();
        const text = try other_page.getText(testing.allocator);
        defer testing.allocator.free(text);
        try testing.expect(text.len > 0);
    }
    try h.deinit();
}

test "CancelToken: cancel() from another thread stops a running operation" {
    var h: Harness = undefined;
    try h.init();
    {
        var doc = try Document.open(&h.ctx, slow_pdf_path);
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();

        const Canceller = struct {
            fn run(token: *CancelToken) void {
                std.Thread.sleep(20 * std.time.ns_per_ms);
                token.cancel();
            }
        };
        var timer = try std.time.Timer.start();
        const thread = try std.Thread.spawn(.{}, Canceller.run, .{&h.token});
        const got = page.toPixmap(1, 0);
        thread.join();
        try testing.expectError(Error.Aborted, got);
        try testing.expect(timer.read() < prompt_ns);
    }
    try h.deinit();
}

test "batch: Options.cancel stops every worker and fails the batch" {
    const data = try readFile(slow_pdf_path);
    defer testing.allocator.free(data);

    // Already cancelled: nothing starts.
    var token = CancelToken{};
    token.cancel();
    try testing.expectError(Error.Aborted, batch.textAll(testing.allocator, data, "application/pdf", .{ .cancel = &token, .quiet = true }));
    token.reset();

    // All four pages are stuck, one per thread, until the deadline.
    var dog = Watchdog{};
    try dog.start();
    defer dog.stop();
    inline for (.{ batch.textAll, batch.renderAll }) |run| {
        var timer = try std.time.Timer.start();
        dog.arm(&token, 50 * std.time.ns_per_ms);
        const got = run(testing.allocator, data, "application/pdf", .{ .cancel = &token, .max_threads = 4, .quiet = true });
        dog.disarm(&token);
        try testing.expectError(Error.Timeout, got);
        try testing.expect(timer.read() < prompt_ns);
        try testing.expect(token.first_child == null); // every worker unlinked
        token.reset();
    }

    // An idle token changes nothing.
    const normal = try readFile("tests/fixtures/multipage.pdf");
    defer testing.allocator.free(normal);
    var plain = try batch.textAll(testing.allocator, normal, "application/pdf", .{ .max_threads = 3, .quiet = true });
    defer plain.deinit();
    var with_token = try batch.textAll(testing.allocator, normal, "application/pdf", .{ .max_threads = 3, .quiet = true, .cancel = &token });
    defer with_token.deinit();
    try testing.expectEqual(plain.pages.len, with_token.pages.len);
    for (plain.pages, with_token.pages) |a, b| try testing.expectEqualSlices(u8, a.data.?, b.data.?);
}

// ============================================================================
// Strict PDF-only open
// ============================================================================

const format_fixtures = [_][]const u8{
    "tests/fixtures/formats/sample.cbz",
    "tests/fixtures/formats/sample.docx",
    "tests/fixtures/formats/sample.epub",
    "tests/fixtures/formats/sample.fb2",
    "tests/fixtures/formats/sample.html",
    "tests/fixtures/formats/sample.png",
    "tests/fixtures/formats/sample.svg",
    "tests/fixtures/formats/sample.txt",
    "tests/fixtures/formats/sample.xps",
    xps_loop_path,
};

test "strict open: bytes declared as PDF open only if they are a PDF" {
    var ctx = try Context.init();
    defer ctx.deinit();
    c.c.fz_set_warning_callback(ctx.ptr, null, null);
    c.c.fz_set_error_callback(ctx.ptr, null, null);

    var sniffed: usize = 0;
    for (format_fixtures) |path| {
        const data = try readFile(path);
        defer testing.allocator.free(data);

        // The default open goes by content: "application/pdf" is only a hint.
        if (Document.openFromMemory(&ctx, data, "application/pdf")) |opened| {
            var doc = opened;
            defer doc.deinit();
            try testing.expect(!doc.isPdf());
            sniffed += 1;
        } else |_| {}

        // Strict: none of them is a PDF.
        try testing.expectError(Error.OpenFailed, Document.openPdfFromMemory(&ctx, data));
        try testing.expectError(Error.OpenFailed, Document.openFromMemoryWith(&ctx, data, .{ .strict_format = true }));
        try testing.expectError(Error.OpenFailed, Document.openFromMemoryWith(&ctx, data, .{ .magic = ".pdf", .strict_format = true, .copy = true }));
    }
    // XPS, SVG, CBZ and PNG are in every build; -Dhtml adds EPUB, FB2, HTML
    // and DOCX. (PyMuPDF 2.2 opens the same set through filetype="pdf".)
    try testing.expect(sniffed >= 5);
    if (build_options.html) try testing.expect(sniffed >= 9);
}

test "strict open: PDFs open exactly as before" {
    var ctx = try Context.init();
    defer ctx.deinit();
    c.c.fz_set_warning_callback(ctx.ptr, null, null);
    c.c.fz_set_error_callback(ctx.ptr, null, null);

    const files = [_][]const u8{
        "tests/fixtures/sample.pdf",
        "tests/fixtures/text_sample.pdf",
        "tests/fixtures/multipage.pdf",
        "tests/fixtures/malformed_bad_xref.pdf", // repaired by the PDF parser
        "tests/fixtures/malformed_truncated.pdf",
        "tests/fixtures/password_aes256.pdf",
    };
    for (files) |path| {
        const data = try readFile(path);
        defer testing.allocator.free(data);

        var loose = try Document.openFromMemory(&ctx, data, "application/pdf");
        defer loose.deinit();
        var strict = try Document.openPdfFromMemory(&ctx, data);
        defer strict.deinit();
        try testing.expect(strict.isPdf());
        try testing.expectEqual(try loose.pageCount(), try strict.pageCount());
        try testing.expectEqual(try loose.needsPassword(), try strict.needsPassword());
        if (try strict.needsPassword()) continue;

        var loose_page = try loose.loadPage(0);
        defer loose_page.deinit();
        var strict_page = try strict.loadPage(0);
        defer strict_page.deinit();
        try expectSame(runOp(.text, &loose_page), runOp(.text, &strict_page));
        try expectSame(runOp(.to_pixmap, &loose_page), runOp(.to_pixmap, &strict_page));
    }
}

test "strict open: the copying variant owns its bytes" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const data = try readFile("tests/fixtures/text_sample.pdf");

    var doc = try Document.openFromMemoryWith(&ctx, data, .{ .strict_format = true, .copy = true });
    defer doc.deinit();
    @memset(data, 0xAA);
    testing.allocator.free(data);

    var page = try doc.loadPage(0);
    defer page.deinit();
    const text = try page.getText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(text.len > 0);
}

test "strict open: the declared type decides, whatever it is" {
    var ctx = try Context.init();
    defer ctx.deinit();
    c.c.fz_set_warning_callback(ctx.ptr, null, null);
    c.c.fz_set_error_callback(ctx.ptr, null, null);

    const xps = try readFile("tests/fixtures/formats/sample.xps");
    defer testing.allocator.free(xps);
    const pdf = try readFile("tests/fixtures/sample.pdf");
    defer testing.allocator.free(pdf);

    // An XPS declared as XPS opens; a PDF declared as XPS does not.
    var doc = try Document.openFromMemoryWith(&ctx, xps, .{ .magic = ".xps", .strict_format = true });
    try testing.expect(!doc.isPdf());
    try testing.expectEqual(@as(i32, 1), try doc.pageCount());
    doc.deinit();
    try testing.expectError(Error.OpenFailed, Document.openFromMemoryWith(&ctx, pdf, .{ .magic = ".xps", .strict_format = true }));
    // (the default open would have opened that PDF as a PDF)
    var loose = try Document.openFromMemory(&ctx, pdf, ".xps");
    try testing.expect(loose.isPdf());
    loose.deinit();

    // No handler claims the declared type: nothing to open with.
    try testing.expectError(Error.OpenFailed, Document.openFromMemoryWith(&ctx, pdf, .{ .magic = "application/x-nonsense", .strict_format = true }));
    try testing.expectError(Error.OpenFailed, Document.openFromMemoryWith(&ctx, pdf, .{ .magic = "", .strict_format = true }));
    // Not a document at all.
    try testing.expectError(Error.OpenFailed, Document.openPdfFromMemory(&ctx, "hello, this is not a PDF"));
    try testing.expectError(Error.OpenFailed, Document.openPdfFromMemory(&ctx, ""));
}

test "strict open: batch.Options.strict_format" {
    const xps = try readFile("tests/fixtures/formats/sample.xps");
    defer testing.allocator.free(xps);
    const pdf = try readFile("tests/fixtures/multipage.pdf");
    defer testing.allocator.free(pdf);

    var loose = try batch.textAll(testing.allocator, xps, "application/pdf", .{ .quiet = true });
    loose.deinit();
    try testing.expectError(Error.OpenFailed, batch.textAll(testing.allocator, xps, "application/pdf", .{ .quiet = true, .strict_format = true }));

    var plain = try batch.textAll(testing.allocator, pdf, "application/pdf", .{ .quiet = true, .max_threads = 3 });
    defer plain.deinit();
    var strict = try batch.textAll(testing.allocator, pdf, "application/pdf", .{ .quiet = true, .max_threads = 3, .strict_format = true });
    defer strict.deinit();
    try testing.expectEqual(plain.pages.len, strict.pages.len);
    for (plain.pages, strict.pages) |a, b| try testing.expectEqualSlices(u8, a.data.?, b.data.?);
}
