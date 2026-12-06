//! Memory and timing of one document, for benchmarks/build_options_cost.py
//! (the cost of `-Dcjk-fonts` and `-Dhtml`).
//!
//!   mupdf-build-options-bench <file> [--iters N] [--scale S]
//!
//! Prints one JSON line. Memory is sampled at three points: `idle` (context
//! created, file not yet opened), `text` (after extracting the text of every
//! page --iters times, as PyMuPDF-layout text with PyMuPDF's options, which
//! also draws annotations and form fields) and `render` (after rendering
//! page 0 at --scale --iters times). Each sample has
//!   rss_kb   resident memory
//!   anon_kb  the part that is the process's own (heap, stacks, written data)
//!   file_kb  the part that is pages of the executable read from disk: code
//!            and constant data such as built-in fonts. The kernel can drop
//!            and re-read these, and processes running the same binary
//!            share them.
//! Also: text_ms / render_ms (median of the iterations), first_text_ms (the
//! first iteration, which pays for loading fonts), peak_rss_kb (high-water
//! mark) and text_bytes (to check that builds agree on the text).
//!
//! Memory is read from /proc/self/status (Linux); 0 elsewhere.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

const Memory = struct { rss_kb: u64 = 0, anon_kb: u64 = 0, file_kb: u64 = 0, peak_kb: u64 = 0 };

fn memory() Memory {
    var buf: [4096]u8 = undefined;
    const data = std.fs.cwd().readFile("/proc/self/status", &buf) catch return .{};
    var m = Memory{};
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const field: *u64 = if (std.mem.startsWith(u8, line, "VmRSS:"))
            &m.rss_kb
        else if (std.mem.startsWith(u8, line, "RssAnon:"))
            &m.anon_kb
        else if (std.mem.startsWith(u8, line, "RssFile:"))
            &m.file_kb
        else if (std.mem.startsWith(u8, line, "VmHWM:"))
            &m.peak_kb
        else
            continue;
        var parts = std.mem.tokenizeAny(u8, line, " \t");
        _ = parts.next();
        field.* = std.fmt.parseInt(u64, parts.next() orelse "0", 10) catch 0;
    }
    return m;
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

pub fn main() !void {
    const args = try std.process.argsAlloc(alloc);
    if (args.len < 2) {
        std.debug.print("usage: mupdf-build-options-bench <file> [--iters N] [--scale S]\n", .{});
        std.process.exit(2);
    }
    var iters: usize = 15;
    var scale: f32 = 2.0;
    var i: usize = 2;
    while (i + 1 < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--iters")) iters = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--scale")) scale = try std.fmt.parseFloat(f32, args[i + 1]);
    }

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, null, null);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, null, null);
    const idle = memory();

    var doc = try mupdf.Document.open(&ctx, args[1]);
    defer doc.deinit();
    const pages = try doc.pageCount();

    const text_times = try alloc.alloc(f64, iters);
    var text_bytes: usize = 0;
    var first_text_ms: f64 = 0;
    for (text_times, 0..) |*t, iteration| {
        var timer = try std.time.Timer.start();
        text_bytes = 0;
        var n: i32 = 0;
        while (n < pages) : (n += 1) {
            var page = try doc.loadPage(n);
            defer page.deinit();
            const text = try page.getTextAs(.text_pymupdf, alloc, mupdf.TextOptions.pymupdf);
            text_bytes += text.len;
            alloc.free(text);
        }
        t.* = @as(f64, @floatFromInt(timer.read())) / 1e6;
        if (iteration == 0) first_text_ms = t.*;
    }
    const after_text = memory();

    const render_times = try alloc.alloc(f64, iters);
    for (render_times) |*t| {
        var timer = try std.time.Timer.start();
        var page = try doc.loadPage(0);
        defer page.deinit();
        var pix = try page.toPixmap(scale, 0);
        pix.deinit();
        t.* = @as(f64, @floatFromInt(timer.read())) / 1e6;
    }
    const after_render = memory();

    var out: [1024]u8 = undefined;
    try std.fs.File.stdout().writeAll(try std.fmt.bufPrint(&out, "{{\"pages\":{d},\"text_ms\":{d:.4},\"first_text_ms\":{d:.4},\"render_ms\":{d:.4},\"text_bytes\":{d},\"peak_rss_kb\":{d}," ++
        "\"idle\":{{\"rss_kb\":{d},\"anon_kb\":{d},\"file_kb\":{d}}}," ++
        "\"text\":{{\"rss_kb\":{d},\"anon_kb\":{d},\"file_kb\":{d}}}," ++
        "\"render\":{{\"rss_kb\":{d},\"anon_kb\":{d},\"file_kb\":{d}}}}}\n", .{
        pages,                median(text_times),    first_text_ms,         median(render_times), text_bytes, after_render.peak_kb,
        idle.rss_kb,          idle.anon_kb,          idle.file_kb,
        after_text.rss_kb,    after_text.anon_kb,    after_text.file_kb,
        after_render.rss_kb,  after_render.anon_kb,  after_render.file_kb,
    }));
}
