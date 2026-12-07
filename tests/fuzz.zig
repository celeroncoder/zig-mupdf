//! Mutation fuzz loop for zig-mupdf.
//!
//! Takes the documents in tests/fixtures/, applies random byte-level mutations and
//! runs every mutant through open -> count -> metadata -> load page -> bound ->
//! hasDrawings (aborts the page run at the first path) -> countDrawings ->
//! text -> image list -> image extraction -> render -> PNG. Any MuPDF
//! exception that escapes a fz_try aborts the process (exit 1), so simply
//! finishing the loop is the pass criterion.
//!
//! Hangs: a monitor thread ends the process (exit 3) when one mutant takes
//! longer than `hang_limit_s`, naming the iteration; the mutant is in
//! zig-out/fuzz-current.pdf. Without it a hang looked like a slow run.
//!
//! Cancellation: MuPDF runs on a counting allocator, and for one mutant in
//! four a `CancelToken` on the context fires at a random allocation, so
//! calls are stopped half-way on arbitrary input. The summary reports how
//! often that happened and how much MuPDF memory is still allocated once
//! the context is gone (a leak in an abort path shows up there).
//!
//! Usage:
//!   zig build fuzz -- [iterations] [seed] [corpus_dir] [cancel_every]
//!   zig-out/bin/mupdf-fuzz 3000 1 tests/fixtures
//!
//! `cancel_every`: cancel one mutant in this many (default 4; 0 = never).

const std = @import("std");
const mupdf = @import("mupdf");

const max_pages_per_doc = 3;
const max_render_pixels: f32 = 2_000_000;
const max_images_per_page = 8;
const common = @import("fuzz_common.zig");
const HangMonitor = common.HangMonitor;
const Tripwire = common.Tripwire;
/// Longest one mutant may take before the run is declared hung.
const hang_limit_s = 60;

var quiet_messages: usize = 0;

/// Swallow MuPDF's per-error/warning chatter, but always surface the fatal
/// "aborting process" message so a crash is visible in the log.
fn onMessage(_: ?*anyopaque, message: [*c]const u8) callconv(.c) void {
    const msg = std.mem.span(message);
    if (std.mem.indexOf(u8, msg, "aborting process") != null) {
        std.debug.print("FATAL: {s}\n", .{msg});
    } else {
        quiet_messages += 1;
    }
}

/// Accept both `T` and `Error!T` so the harness compiles against the API
/// before and after the fallible-call refactor.
fn val(x: anytype) ?Payload(@TypeOf(x)) {
    return switch (@typeInfo(@TypeOf(x))) {
        .error_union => x catch null,
        else => x,
    };
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
}

fn mutate(rng: std.Random, src: []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    try out.appendSlice(alloc, src);
    const tokens = [_][]const u8{ "-1", "0", "R", " 0 R", "<<", ">>", "[", "]", "obj", "endobj", "stream", "/Parent 2 0 R", "/Count", "/Kids", "/MediaBox [0 0 0 0]", "99999999999", "/Length 0", "(", ")", "%%EOF", "xref" };
    const n_mut = 1 + rng.uintLessThan(usize, 8);
    for (0..n_mut) |_| {
        if (out.items.len == 0) try out.append(alloc, '%');
        const pos = rng.uintLessThan(usize, out.items.len);
        switch (rng.uintLessThan(u8, 6)) {
            0 => out.items[pos] = rng.int(u8), // random byte
            1 => out.items[pos] ^= @as(u8, 1) << rng.int(u3), // bit flip
            2 => { // delete a range
                const len = @min(out.items.len - pos, 1 + rng.uintLessThan(usize, 32));
                out.replaceRangeAssumeCapacity(pos, len, &.{});
            },
            3 => try out.insertSlice(alloc, pos, tokens[rng.uintLessThan(usize, tokens.len)]),
            4 => out.shrinkRetainingCapacity(pos), // truncate
            else => { // duplicate a chunk
                const len = @min(out.items.len - pos, 1 + rng.uintLessThan(usize, 64));
                const chunk = try alloc.dupe(u8, out.items[pos .. pos + len]);
                defer alloc.free(chunk);
                try out.insertSlice(alloc, rng.uintLessThan(usize, out.items.len), chunk);
            },
        }
    }
}

fn exercise(ctx: *mupdf.Context, data: []const u8, alloc: std.mem.Allocator) void {
    // The PDF-only open: whatever the bytes are, only the PDF parser runs.
    if (mupdf.Document.openPdfFromMemory(ctx, data)) |opened| {
        var strict = opened;
        _ = val(strict.pageCount());
        strict.deinit();
    } else |_| {}

    var doc = mupdf.Document.openFromMemory(ctx, data, "application/pdf") catch return;
    defer doc.deinit();

    // Password state: the getters must not undo authenticate() (KHU-26), and
    // a failed attempt after a good one restores the good key.
    _ = val(doc.needsPassword());
    _ = val(doc.authenticate(""));
    _ = val(doc.authenticate("user-pw")); // tests/fixtures/password_*.pdf
    _ = val(doc.authenticate("wrong"));
    _ = val(doc.needsPassword());
    _ = doc.isEncrypted();
    _ = doc.hasEncryption();
    var meta = doc.getAllMetadata(alloc) catch null;
    if (meta) |*m| m.deinit();

    // extractImage on arbitrary xrefs: out of range, non-images, broken streams.
    for ([_]i32{ -1, 0, 1, 2, 3, 5, 8, 13, 100000 }) |xref| {
        var img = doc.extractImage(alloc, xref) catch continue;
        img.deinit(alloc);
    }

    const count = val(doc.pageCount()) orelse return;
    var i: i32 = 0;
    while (i < @min(count, max_pages_per_doc)) : (i += 1) {
        var page = doc.loadPage(i) catch continue;
        defer page.deinit();

        const b = val(page.bounds()) orelse continue;
        _ = page.rotation();

        // hasDrawings stops interpretation with a MuPDF abort; the text and
        // render calls below then reuse the same page after it.
        _ = val(page.hasDrawings());
        _ = val(page.countDrawings());

        if (page.getText(alloc)) |text| alloc.free(text) else |_| {}
        if (page.getTextAs(.text_pymupdf, alloc, mupdf.TextOptions.pymupdf)) |text| alloc.free(text) else |_| {}

        if (page.getImages(alloc)) |images| {
            defer alloc.free(images);
            for (images[0..@min(images.len, max_images_per_page)]) |info| {
                _ = info.colorspace.len + info.alt_colorspace.len + info.ref_name.len + info.filter.len;
                var img = doc.extractImage(alloc, info.xref) catch continue;
                img.deinit(alloc);
            }
        } else |_| {}

        const area = @abs(b.width() * b.height());
        const scale: f32 = 0.25;
        if (!(area * scale * scale < max_render_pixels)) continue; // also rejects NaN
        var pix = page.toPixmap(scale, 0) catch continue;
        defer pix.deinit();
        if (pix.toPng(alloc)) |png| alloc.free(png) else |_| {}
        if (pix.toPngWith(alloc, .{ .compression = .fast })) |png| alloc.free(png) else |_| {}
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var args = std.process.args();
    _ = args.skip();
    const iterations = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 3000;
    const seed = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 1;
    const corpus_dir = args.next() orelse "tests/fixtures";
    const cancel_every = if (args.next()) |s| try std.fmt.parseInt(u32, s, 10) else 4;

    // Load corpus.
    var corpus = std.ArrayListUnmanaged([]u8){};
    defer {
        for (corpus.items) |item| alloc.free(item);
        corpus.deinit(alloc);
    }
    var dir = try std.fs.cwd().openDir(corpus_dir, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        // Every file counts, not only PDFs: MuPDF picks the format from the
        // content, so an upload declared as PDF can be an SVG or, in a
        // `-Dhtml` build, an EPUB or HTML document (tests/fixtures/formats).
        if (entry.kind != .file or entry.name[0] == '.' or std.mem.endsWith(u8, entry.name, ".json")) continue;
        try corpus.append(alloc, try dir.readFileAlloc(alloc, entry.name, 16 << 20));
    }
    std.mem.sort([]u8, corpus.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return a.len < b.len or (a.len == b.len and std.mem.order(u8, a, b) == .lt);
        }
    }.lt);
    if (corpus.items.len == 0) return error.EmptyCorpus;

    // MuPDF allocates through a counting allocator: it gives the tripwire
    // its allocation points and the final count of what was never freed.
    var tracking = mupdf.testing.TrackingAllocator.init(std.heap.c_allocator);
    var tripwire = Tripwire{};
    tracking.on_alloc = Tripwire.onAlloc;
    tracking.on_alloc_ctx = &tripwire;
    var ctx = try mupdf.Context.initWithOptions(tracking.fzAlloc(), null, mupdf.Context.default_store_size);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, onMessage, null);
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, onMessage, null);
    ctx.setCancelToken(&tripwire.token);

    var monitor = HangMonitor{ .timer = try std.time.Timer.start(), .limit_s = hang_limit_s, .input_path = "zig-out/fuzz-current.pdf" };
    const monitor_thread = try std.Thread.spawn(.{}, HangMonitor.run, .{&monitor});

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    // A second stream for the cancellation choices, so the mutants of a
    // given seed are the ones they always were.
    var cancel_prng = std.Random.DefaultPrng.init(seed ^ 0x9e3779b97f4a7c15);
    const cancel_rng = cancel_prng.random();
    var cancelled: usize = 0;
    // Allocations a mutant typically needs: where to aim the tripwire.
    var typical_allocs: usize = 64;
    var buf = std.ArrayListUnmanaged(u8){};
    defer buf.deinit(alloc);

    std.debug.print("fuzz: corpus={d} files, iterations={d}, seed={d}\n", .{ corpus.items.len, iterations, seed });
    var timer = try std.time.Timer.start();
    for (0..iterations) |iter| {
        const src = corpus.items[rng.uintLessThan(usize, corpus.items.len)];
        try mutate(rng, src, &buf, alloc);
        // Record the mutant being processed so a crash can be reproduced.
        std.fs.cwd().writeFile(.{ .sub_path = "zig-out/fuzz-current.pdf", .data = buf.items }) catch {};
        std.debug.print("iter {d}\n", .{iter});
        monitor.begin(iter);

        const allocs_before = tracking.allocations;
        const trip = cancel_every != 0 and cancel_rng.uintLessThan(u32, cancel_every) == 0;
        if (trip) tripwire.trip_at = allocs_before + 1 + cancel_rng.uintLessThan(usize, 2 * typical_allocs);
        exercise(&ctx, buf.items, alloc);
        tripwire.trip_at = 0;
        if (tripwire.token.isCancelled()) {
            cancelled += 1;
            tripwire.token.reset();
        } else if (!trip) {
            typical_allocs = @max(16, (typical_allocs * 7 + (tracking.allocations - allocs_before)) / 8);
        }
    }
    const secs = @as(f64, @floatFromInt(timer.read())) / 1e9;
    monitor.done.store(true, .monotonic);
    monitor_thread.join();

    ctx.deinit();
    std.debug.print("fuzz: completed {d}/{d} iterations in {d:.1}s, 0 aborts, 0 hangs (limit {d} s per mutant) ({d} MuPDF errors/warnings handled)\n", .{ iterations, iterations, secs, hang_limit_s, quiet_messages });
    std.debug.print("fuzz: {d} mutants were cancelled at a random point inside a call; MuPDF memory still allocated after the context was dropped: {d} blocks, {d} bytes\n", .{ cancelled, tracking.live_blocks, tracking.live_bytes });
}
