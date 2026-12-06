//! Whole-document benchmark: sequential page loop vs `mupdf.batch` fan-out.
//!
//! Usage: zig build bench-batch -Doptimize=ReleaseFast -- <op> [pdf] [threads] [iterations]
//!
//!   op          text | render   time all-pages text / all-pages render at 1x (no PNG encode)
//!               dump            write every page's text to stdout, for diffing
//!   threads     0 = sequential baseline: one context, one document, a plain
//!                   `loadPage` + `getText` / `toPixmap` loop (no batch API)
//!               N = `mupdf.batch` with max_threads = N
//!   iterations  timed iterations after 3 warm-ups (default 10)
//!
//! Every iteration includes opening the document. Timing ops print one JSON
//! object: {"op":..,"threads":..,"median_ms":..,...}. benchmarks/batch_benchmark.py
//! runs each configuration in a fresh process and checks that `dump` output is
//! identical for every thread count.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;
const magic = "application/pdf";

const Op = enum { text, render, dump };

/// The pre-batch way: one thread, one context, one document.
fn sequential(op: Op, data: []const u8, out: ?*std.ArrayListUnmanaged(u8)) !usize {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, null, null);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, null, null);
    var doc = try mupdf.Document.openFromMemory(&ctx, data, magic);
    defer doc.deinit();

    var bytes: usize = 0;
    const count = try doc.pageCount();
    var i: i32 = 0;
    while (i < count) : (i += 1) {
        var page = try doc.loadPage(i);
        defer page.deinit();
        switch (op) {
            .text, .dump => {
                const text = try page.getText(alloc);
                defer alloc.free(text);
                bytes += text.len;
                if (out) |o| try appendPage(o, i, text);
            },
            .render => {
                var pix = try page.toPixmap(1.0, 0);
                defer pix.deinit();
                bytes += @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
            },
        }
    }
    return bytes;
}

fn parallel(op: Op, data: []const u8, threads: usize, out: ?*std.ArrayListUnmanaged(u8)) !usize {
    const opts = mupdf.batch.Options{ .max_threads = threads, .quiet = true };
    var result = switch (op) {
        .text, .dump => try mupdf.batch.textAll(alloc, data, magic, opts),
        .render => try mupdf.batch.renderAll(alloc, data, magic, opts),
    };
    defer result.deinit();
    if (result.failedCount() != 0) return error.PagesFailed;

    var bytes: usize = 0;
    for (result.pages) |p| {
        bytes += p.data.?.len;
        if (out) |o| try appendPage(o, p.page, p.data.?);
    }
    return bytes;
}

fn appendPage(out: *std.ArrayListUnmanaged(u8), page: i32, text: []const u8) !void {
    var hdr: [48]u8 = undefined;
    try out.appendSlice(alloc, try std.fmt.bufPrint(&hdr, "=== page {d} ({d} bytes) ===\n", .{ page, text.len }));
    try out.appendSlice(alloc, text);
    try out.append(alloc, '\n');
}

fn run(op: Op, data: []const u8, threads: usize, out: ?*std.ArrayListUnmanaged(u8)) !usize {
    return if (threads == 0) sequential(op, data, out) else parallel(op, data, threads, out);
}

fn lessThan(_: void, a: f64, b: f64) bool {
    return a < b;
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.skip();
    const op_name = args.next() orelse "text";
    const op = std.meta.stringToEnum(Op, op_name) orelse {
        std.debug.print("unknown op '{s}' (text | render | dump)\n", .{op_name});
        std.process.exit(2);
    };
    const path = args.next() orelse "examples/example.pdf";
    const threads = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 0;
    const iters = @max(1, if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 10);

    const data = try std.fs.cwd().readFileAlloc(alloc, path, 1 << 30);
    defer alloc.free(data);
    const stdout = std.fs.File.stdout();

    if (op == .dump) {
        var out = std.ArrayListUnmanaged(u8){};
        defer out.deinit(alloc);
        _ = try run(op, data, threads, &out);
        try stdout.writeAll(out.items);
        return;
    }

    const samples = try alloc.alloc(f64, iters);
    defer alloc.free(samples);
    var bytes: usize = 0;
    for (0..3) |_| bytes = try run(op, data, threads, null); // warm-up
    for (samples) |*s| {
        var t = try std.time.Timer.start();
        bytes = try run(op, data, threads, null);
        s.* = @as(f64, @floatFromInt(t.read())) / 1e6;
    }
    std.mem.sort(f64, samples, {}, lessThan);
    var sum: f64 = 0;
    for (samples) |s| sum += s;

    var buf: [320]u8 = undefined;
    try stdout.writeAll(try std.fmt.bufPrint(&buf, "{{\"op\":\"{s}\",\"threads\":{d},\"iterations\":{d},\"median_ms\":{d:.3},\"mean_ms\":{d:.3},\"min_ms\":{d:.3},\"max_ms\":{d:.3},\"output_bytes\":{d}}}\n", .{
        op_name, threads, iters, samples[iters / 2], sum / @as(f64, @floatFromInt(iters)), samples[0], samples[iters - 1], bytes,
    }));
}
