//! Memory and timing of one document, for benchmarks/build_options_cost.py
//! (the cost of `-Dcjk-fonts` and `-Dhtml`).
//!
//!   mupdf-build-options-bench <file> [--iters N] [--scale S]
//!
//! Prints one JSON line:
//!   idle_rss_kb          resident memory after creating the context, before
//!                        the file is read or opened
//!   text_ms              median time to extract the text of every page
//!                        (PyMuPDF-layout text with PyMuPDF's options, which
//!                        also draws annotations and form fields)
//!   render_ms            median time to render page 0 at --scale
//!   rss_after_text_kb    resident memory once the text loop is done
//!   rss_after_render_kb  the same after the render loop
//!   peak_rss_kb          high-water mark of the whole process
//!   text_bytes           length of the text, to check builds agree
//!
//! Resident memory is read from /proc/self/statm (Linux); 0 elsewhere.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

fn rssKb() u64 {
    var buf: [128]u8 = undefined;
    const data = std.fs.cwd().readFile("/proc/self/statm", &buf) catch return 0;
    var fields = std.mem.tokenizeScalar(u8, data, ' ');
    _ = fields.next();
    const pages = std.fmt.parseInt(u64, fields.next() orelse return 0, 10) catch return 0;
    return pages * std.heap.pageSize() / 1024;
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
    const idle_rss = rssKb();

    var doc = try mupdf.Document.open(&ctx, args[1]);
    defer doc.deinit();
    const pages = try doc.pageCount();

    const text_times = try alloc.alloc(f64, iters);
    var text_bytes: usize = 0;
    for (text_times) |*t| {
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
    }
    const rss_after_text = rssKb();

    const render_times = try alloc.alloc(f64, iters);
    for (render_times) |*t| {
        var timer = try std.time.Timer.start();
        var page = try doc.loadPage(0);
        defer page.deinit();
        var pix = try page.toPixmap(scale, 0);
        pix.deinit();
        t.* = @as(f64, @floatFromInt(timer.read())) / 1e6;
    }
    const rss_after_render = rssKb();

    var out: [512]u8 = undefined;
    try std.fs.File.stdout().writeAll(try std.fmt.bufPrint(&out, "{{\"pages\":{d},\"idle_rss_kb\":{d},\"text_ms\":{d:.4},\"render_ms\":{d:.4},\"rss_after_text_kb\":{d},\"rss_after_render_kb\":{d},\"peak_rss_kb\":{d},\"text_bytes\":{d}}}\n", .{
        pages,
        idle_rss,
        median(text_times),
        median(render_times),
        rss_after_text,
        rss_after_render,
        std.posix.getrusage(std.posix.rusage.SELF).maxrss,
        text_bytes,
    }));
}
