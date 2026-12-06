//! Tests for Page.hasDrawings / Page.countDrawings, PyMuPDF's
//! `bool(page.get_drawings())` / `len(page.get_drawings())`.
//!
//! Every expected value was produced by PyMuPDF 2.2 (MuPDF 1.28.6) on the
//! same PDF; benchmarks/drawings_parity.py generates the same cases and
//! diffs the two libraries page by page.

const std = @import("std");
const testing = std.testing;
const Context = @import("context.zig").Context;
const document = @import("document.zig");
const Document = document.Document;

// ============================================================================
// Minimal one-page PDF writer for hand-written content streams
// ============================================================================

const Spec = struct {
    content: []const u8,
    resources: []const u8 = "",
    /// Objects numbered from 5 (object 4 is the page content stream).
    extra: []const []const u8 = &.{},
    page_extra: []const u8 = "",
    catalog_extra: []const u8 = "",
};

fn streamObj(comptime dict: []const u8, comptime data: []const u8) []const u8 {
    return std.fmt.comptimePrint("<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

fn buildPdf(alloc: std.mem.Allocator, spec: Spec) ![]u8 {
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(alloc);
    const n_objs = 4 + spec.extra.len;
    const offsets = try alloc.alloc(usize, n_objs + 1);
    defer alloc.free(offsets);

    try out.appendSlice(alloc, "%PDF-1.7\n");
    for (1..n_objs + 1) |num| {
        offsets[num] = out.items.len;
        try out.print(alloc, "{d} 0 obj\n", .{num});
        switch (num) {
            1 => try out.print(alloc, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{spec.catalog_extra}),
            2 => try out.appendSlice(alloc, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            3 => try out.print(alloc, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << {s} >> /Contents 4 0 R {s} >>", .{ spec.resources, spec.page_extra }),
            4 => try out.print(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ spec.content.len, spec.content }),
            else => try out.appendSlice(alloc, spec.extra[num - 5]),
        }
        try out.appendSlice(alloc, "\nendobj\n");
    }
    const xref = out.items.len;
    try out.print(alloc, "xref\n0 {d}\n0000000000 65535 f \n", .{n_objs + 1});
    for (1..n_objs + 1) |num| try out.print(alloc, "{d:0>10} 00000 n \n", .{offsets[num]});
    try out.print(alloc, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ n_objs + 1, xref });
    return out.toOwnedSlice(alloc);
}

const Expect = struct { has: bool, count: usize };

fn check(spec: Spec, want: Expect) !void {
    const bytes = try buildPdf(testing.allocator, spec);
    defer testing.allocator.free(bytes);
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.openFromMemory(&ctx, bytes, "application/pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    try testing.expectEqual(want.has, try page.hasDrawings());
    try testing.expectEqual(want.count, try page.countDrawings());
}

const font = "/Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >>";
const text = "BT /F1 12 Tf 20 250 Td (Hello) Tj ET\n";
const img_1x1 = streamObj("/Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
const form_with_path = streamObj("/Type /XObject /Subtype /Form /BBox [0 0 300 300]", "10 10 50 50 re f");

// ============================================================================
// The low-text-page cases the OCR decision depends on
// ============================================================================

test "hasDrawings: empty page has none" {
    try check(.{ .content = "" }, .{ .has = false, .count = 0 });
}

test "hasDrawings: text only has none" {
    try check(.{ .content = text, .resources = font }, .{ .has = false, .count = 0 });
}

test "hasDrawings: text on a background rect" {
    try check(.{ .content = "0.9 g 0 0 300 300 re f 0 g " ++ text, .resources = font }, .{ .has = true, .count = 1 });
}

test "hasDrawings: table of lines" {
    const grid = "20 40 m 280 40 l S 20 60 m 280 60 l S 20 80 m 280 80 l S 20 40 m 20 80 l S 150 40 m 150 80 l S 280 40 m 280 80 l S";
    try check(.{ .content = grid }, .{ .has = true, .count = 6 });
}

test "hasDrawings: image only has none" {
    try check(.{
        .content = "q 100 0 0 100 50 50 cm /Im0 Do Q",
        .resources = "/XObject << /Im0 5 0 R >>",
        .extra = &.{img_1x1},
    }, .{ .has = false, .count = 0 });
    try check(.{ .content = "q 100 0 0 100 50 50 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \x80 EI Q" }, .{ .has = false, .count = 0 });
}

test "hasDrawings: paths inside (nested) form XObjects count" {
    try check(.{
        .content = "/Fx Do",
        .resources = "/XObject << /Fx 5 0 R >>",
        .extra = &.{form_with_path},
    }, .{ .has = true, .count = 1 });
    try check(.{
        .content = "/Fy Do",
        .resources = "/XObject << /Fy 6 0 R >>",
        .extra = &.{ form_with_path, streamObj("/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Resources << /XObject << /Fx 5 0 R >> >>", "/Fx Do") },
    }, .{ .has = true, .count = 1 });
    // A form XObject with only text is not a drawing.
    try check(.{
        .content = "/Fx Do",
        .resources = "/XObject << /Fx 5 0 R >>",
        .extra = &.{streamObj("/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Resources << " ++ font ++ " >>", text)},
    }, .{ .has = false, .count = 0 });
}

// ============================================================================
// What PyMuPDF does and does not count
// ============================================================================

test "hasDrawings: paths without segments, unpainted paths and clips do not count" {
    try check(.{ .content = "10 10 m f" }, .{ .has = false, .count = 0 });
    try check(.{ .content = "10 10 m h f" }, .{ .has = false, .count = 0 });
    try check(.{ .content = "10 10 m h S" }, .{ .has = false, .count = 0 });
    try check(.{ .content = "10 10 100 100 re n" }, .{ .has = false, .count = 0 });
    try check(.{ .content = "10 10 100 100 re W n" }, .{ .has = false, .count = 0 });
    try check(.{ .content = "q 10 10 100 100 re W n " ++ text ++ " Q", .resources = font }, .{ .has = false, .count = 0 });
}

test "hasDrawings: invisible, zero-size, off-page and clipped-away paths count" {
    try check(.{ .content = "50 50 0 0 re f" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "1 J 50 50 m 50 50 l S" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "0 w 10 10 m 100 100 l S" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "/G0 gs 10 10 100 100 re f", .resources = "/ExtGState << /G0 << /ca 0 /CA 0 >> >>" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "1 g 10 10 100 100 re f" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "-500 -500 10 10 re f" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "q 0 0 1 1 re W n 200 200 50 50 re f Q" }, .{ .has = true, .count = 1 });
}

test "hasDrawings: text render modes, Type 3 glyphs and shadings are not drawings" {
    try check(.{ .content = "BT 3 Tr /F1 12 Tf 20 250 Td (Hidden) Tj ET", .resources = font }, .{ .has = false, .count = 0 });
    try check(.{ .content = "BT 1 Tr /F1 12 Tf 20 250 Td (Outline) Tj ET", .resources = font }, .{ .has = false, .count = 0 });
    try check(.{ .content = "BT 7 Tr /F1 12 Tf 20 250 Td (Clip) Tj ET", .resources = font }, .{ .has = false, .count = 0 });
    // Type 3 glyph procedures are paths, but reach the device as text.
    try check(.{
        .content = "BT /T3 12 Tf 20 250 Td (aaa) Tj ET",
        .resources = "/Font << /T3 6 0 R >>",
        .extra = &.{
            streamObj("", "500 0 0 0 500 500 d1 0 0 500 500 re f"),
            "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 500 500] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /a 5 0 R >> /Encoding << /Type /Encoding /Differences [97 /a] >> /FirstChar 97 /LastChar 97 /Widths [500] >>",
        },
    }, .{ .has = false, .count = 0 });
    try check(.{
        .content = "/Sh0 sh",
        .resources = "/Shading << /Sh0 5 0 R >>",
        .extra = &.{"<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 300 0] /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> >>"},
    }, .{ .has = false, .count = 0 });
}

test "hasDrawings: tiling pattern cells and image soft masks are interpreted" {
    // The filled rect plus the pattern cell's rect and line.
    try check(.{
        .content = "/Pattern cs /P0 scn 10 10 100 100 re f",
        .resources = "/Pattern << /P0 5 0 R >>",
        .extra = &.{streamObj("/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10 /Resources << >>", "0 0 5 5 re f 5 5 m 10 10 l S")},
    }, .{ .has = true, .count = 2 });
    // The only path is in the soft mask of an image. MuPDF only runs images
    // (and so their masks) for devices with image callbacks, which PyMuPDF's
    // device has.
    try check(.{
        .content = "/G0 gs q 100 0 0 100 50 50 cm /Im0 Do Q",
        .resources = "/ExtGState << /G0 << /SMask << /S /Luminosity /G 5 0 R >> >> >> /XObject << /Im0 6 0 R >>",
        .extra = &.{
            streamObj("/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Group << /S /Transparency /CS /DeviceGray >>", "1 g 0 0 100 100 re f"),
            img_1x1,
        },
    }, .{ .has = true, .count = 1 });
}

test "hasDrawings: optional content that is off is skipped" {
    const ocg_content = "/OC /L0 BDC 10 10 100 100 re f EMC";
    const ocg_res = "/Properties << /L0 5 0 R >>";
    try check(.{
        .content = ocg_content,
        .resources = ocg_res,
        .extra = &.{"<< /Type /OCG /Name (Hidden) >>"},
        .catalog_extra = "/OCProperties << /OCGs [5 0 R] /D << /OFF [5 0 R] >> >>",
    }, .{ .has = false, .count = 0 });
    try check(.{
        .content = ocg_content,
        .resources = ocg_res,
        .extra = &.{"<< /Type /OCG /Name (Shown) >>"},
        .catalog_extra = "/OCProperties << /OCGs [5 0 R] /D << /ON [5 0 R] >> >>",
    }, .{ .has = true, .count = 1 });
}

test "hasDrawings: hidden annotations are skipped" {
    try check(.{
        .content = "",
        .page_extra = "/Annots [5 0 R]",
        .extra = &.{
            "<< /Type /Annot /Subtype /Square /Rect [10 10 100 100] /F 2 /AP << /N 6 0 R >> >>",
            streamObj("/Type /XObject /Subtype /Form /BBox [0 0 90 90]", "0 0 90 90 re S"),
        },
    }, .{ .has = false, .count = 0 });
}

// ============================================================================
// countDrawings: fill/stroke merging, as in PyMuPDF
// ============================================================================

test "countDrawings: a stroke repeating the previous fill merges into it" {
    try check(.{ .content = "10 10 100 100 re B" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "10 10 m 100 10 l 50 100 l b" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "10 10 m 50 100 90 100 130 10 c B" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "10 10 20 20 re 50 50 20 20 re 100 10 m 120 40 l 140 10 l h B" }, .{ .has = true, .count = 1 });
    try check(.{ .content = "10 10 100 100 re f 10 10 100 100 re S" }, .{ .has = true, .count = 1 });
    // Only stroke-after-fill merges.
    try check(.{ .content = "10 10 100 100 re S 10 10 100 100 re f" }, .{ .has = true, .count = 2 });
    // PyMuPDF turns 4 closed stroke lines into a "qu" item but leaves the
    // fill's 4 "l" items, so these do not merge.
    try check(.{ .content = "10 10 m 100 10 l 100 100 l 10 100 l 10 10 l B" }, .{ .has = true, .count = 2 });
    try check(.{ .content = "10 10 100 100 re B 10 10 m 100 10 l 100 100 l 10 100 l 10 10 l B", .page_extra = "/Rotate 90" }, .{ .has = true, .count = 3 });
}

test "hasDrawings: huge matrix (clamped by MuPDF): only the subpath with a segment counts" {
    try check(.{ .content = "q 300000000000000000000000000000000000000 0 0 300000000000000000000000000000000000000 0 0 cm 10 0 0 10 0 0 cm 0 0 m h S 0 0 m 1 1 l S Q" }, .{ .has = true, .count = 1 });
}

// ============================================================================
// Real documents, annotations, other formats, state after an early exit
// ============================================================================

test "hasDrawings: repository fixtures match PyMuPDF" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const no_drawings = [_][:0]const u8{
        "tests/fixtures/text_sample.pdf",
        "tests/fixtures/image_sample.pdf",
        "tests/fixtures/form_sample.pdf",
        "tests/fixtures/multipage.pdf",
        "tests/fixtures/sample.pdf",
    };
    for (no_drawings) |path| {
        var doc = try Document.open(&ctx, path);
        defer doc.deinit();
        var i: i32 = 0;
        while (i < try doc.pageCount()) : (i += 1) {
            var page = try doc.loadPage(i);
            defer page.deinit();
            try testing.expect(!try page.hasDrawings());
            try testing.expectEqual(@as(usize, 0), try page.countDrawings());
        }
    }

    var doc = try Document.open(&ctx, "examples/example.pdf");
    defer doc.deinit();
    var p0 = try doc.loadPage(0);
    defer p0.deinit();
    try testing.expect(try p0.hasDrawings());
    try testing.expectEqual(@as(usize, 542), try p0.countDrawings()); // PyMuPDF
    var p15 = try doc.loadPage(15);
    defer p15.deinit();
    try testing.expectEqual(@as(usize, 733), try p15.countDrawings()); // PyMuPDF
}

test "hasDrawings: drawings_sample.pdf matches PyMuPDF page by page" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, "tests/fixtures/drawings_sample.pdf");
    defer doc.deinit();
    // background rect, merged B subpaths, nested form, pattern fill + cell,
    // image soft mask, Type 3 text, clipped text, square annotation
    const want = [_]usize{ 1, 1, 1, 2, 1, 0, 0, 1 }; // PyMuPDF
    try testing.expectEqual(@as(i32, want.len), try doc.pageCount());
    for (want, 0..) |count, i| {
        var page = try doc.loadPage(@intCast(i));
        defer page.deinit();
        try testing.expectEqual(count > 0, try page.hasDrawings());
        try testing.expectEqual(count, try page.countDrawings());
    }
}

test "hasDrawings: annotation appearance streams count" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, "tests/fixtures/text_sample.pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    try testing.expect(!try page.hasDrawings());

    var annot = try page.createAnnotation(.square);
    annot.setRect(.{ .x0 = 300, .y0 = 300, .x1 = 400, .y1 = 400 });
    annot.update();
    try testing.expect(try page.hasDrawings());
    try testing.expectEqual(@as(usize, 1), try page.countDrawings());
}

test "hasDrawings: non-PDF documents" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const cases = [_]struct { path: [:0]const u8, count: usize }{
        .{ .path = "tests/fixtures/formats/sample.xps", .count = 1 }, // PyMuPDF
        .{ .path = "tests/fixtures/formats/sample.svg", .count = 0 },
        .{ .path = "tests/fixtures/formats/sample.png", .count = 0 },
        .{ .path = "tests/fixtures/formats/sample.cbz", .count = 0 },
    };
    for (cases) |case| {
        var doc = try Document.open(&ctx, case.path);
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();
        try testing.expectEqual(case.count > 0, try page.hasDrawings());
        try testing.expectEqual(case.count, try page.countDrawings());
    }
}

test "hasDrawings: early exit leaves the page and context usable" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, "examples/example.pdf");
    defer doc.deinit();
    var page = try doc.loadPage(3);
    defer page.deinit();

    const text_before = try page.getText(testing.allocator);
    defer testing.allocator.free(text_before);
    for (0..50) |_| try testing.expect(try page.hasDrawings());
    try testing.expectEqual(@as(usize, 524), try page.countDrawings()); // PyMuPDF
    try testing.expect(try page.hasDrawings());

    // The aborted runs did not disturb later interpretation of the page.
    const text_after = try page.getText(testing.allocator);
    defer testing.allocator.free(text_after);
    try testing.expectEqualStrings(text_before, text_after);
    var pix = try page.toPixmap(0.5, 0);
    defer pix.deinit();

    var other = try doc.loadPage(4);
    defer other.deinit();
    try testing.expectEqual(@as(usize, 577), try other.countDrawings()); // PyMuPDF
}

test "hasDrawings: content stream errors before the path are tolerated like PyMuPDF" {
    // A syntax error is reported and interpretation continues.
    try check(.{ .content = "10 10 m ) ] } 10 10 100 100 re f" }, .{ .has = true, .count = 1 });
    // A missing XObject is a warning.
    try check(.{ .content = "/Missing Do 10 10 100 100 re f" }, .{ .has = true, .count = 1 });
}
