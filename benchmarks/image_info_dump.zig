//! Dump Page.getImageInfo / Page.countImages for every page as JSON lines,
//! or time them. Used by scripts/compare_image_info.py against PyMuPDF.
//!
//! Usage:
//!   zig build image-info -- dump <file> [xrefs]
//!       one line per page: {"page":i,"count":n,"images":[{...}, ...]}
//!   zig build image-info -- time <file> <iterations>
//!       {"op":"count_images","ms":..} and {"op":"get_image_info","ms":..},
//!       best-of-N wall time for one pass over all pages (document already open)

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...0x1f => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn dump(ctx: *mupdf.Context, path: []const u8, xrefs: bool, w: *std.Io.Writer) !void {
    var doc = try mupdf.Document.open(ctx, path);
    defer doc.deinit();
    const n = try doc.pageCount();
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        dumpPage(&doc, i, xrefs, w) catch |err| {
            try w.print("{{\"page\":{d},\"error\":\"{s}\"}}\n", .{ i, @errorName(err) });
        };
    }
}

fn dumpPage(doc: *mupdf.Document, i: i32, xrefs: bool, w: *std.Io.Writer) !void {
    {
        var page = try doc.loadPage(i);
        defer page.deinit();
        const count = try page.countImages();
        var info = try page.getImageInfo(alloc, .{ .xrefs = xrefs });
        defer info.deinit();
        try w.print("{{\"page\":{d},\"count\":{d},\"images\":[", .{ i, count });
        for (info.items, 0..) |im, k| {
            if (k > 0) try w.writeByte(',');
            const t = im.transform;
            try w.print(
                "{{\"number\":{d},\"bbox\":[{d},{d},{d},{d}],\"transform\":[{d},{d},{d},{d},{d},{d}]," ++
                    "\"width\":{d},\"height\":{d},\"colorspace\":{d},\"cs-name\":",
                .{ im.number, im.bbox.x0, im.bbox.y0, im.bbox.x1, im.bbox.y1, t.a, t.b, t.c_val, t.d, t.e, t.f, im.width, im.height, im.components },
            );
            try writeJsonString(w, im.cs_name);
            try w.print(",\"xres\":{d},\"yres\":{d},\"bpc\":{d},\"size\":{d},\"has-mask\":{},\"xref\":{d}}}", .{
                im.xres, im.yres, im.bpc, im.size, im.has_mask, im.xref,
            });
        }
        try w.writeAll("]}\n");
    }
}

fn time(ctx: *mupdf.Context, path: []const u8, iterations: usize, w: *std.Io.Writer) !void {
    var doc = try mupdf.Document.open(ctx, path);
    defer doc.deinit();
    const n = try doc.pageCount();

    inline for (.{ "count_images", "get_image_info" }) |op| {
        var best: u64 = std.math.maxInt(u64);
        var total: usize = 0;
        for (0..iterations) |_| {
            var timer = try std.time.Timer.start();
            total = 0;
            var i: i32 = 0;
            while (i < n) : (i += 1) {
                var page = try doc.loadPage(i);
                defer page.deinit();
                if (comptime std.mem.eql(u8, op, "count_images")) {
                    total += try page.countImages();
                } else {
                    var info = try page.getImageInfo(alloc, .{});
                    total += info.items.len;
                    info.deinit();
                }
            }
            best = @min(best, timer.read());
        }
        try w.print("{{\"op\":\"{s}\",\"ms\":{d:.3},\"pages\":{d},\"images\":{d}}}\n", .{
            op, @as(f64, @floatFromInt(best)) / 1e6, n, total,
        });
    }
}

pub fn main() !void {
    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);
    if (args.len < 3) {
        std.debug.print("usage: image-info dump <file> [xrefs] | time <file> <iterations>\n", .{});
        std.process.exit(2);
    }

    var buf: [64 * 1024]u8 = undefined;
    var out = std.fs.File.stdout().writer(&buf);
    const w = &out.interface;

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();

    if (std.mem.eql(u8, args[1], "dump")) {
        const xrefs = args.len > 3 and std.mem.eql(u8, args[3], "xrefs");
        try dump(&ctx, args[2], xrefs, w);
    } else if (std.mem.eql(u8, args[1], "time")) {
        const iterations = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 5;
        try time(&ctx, args[2], iterations, w);
    } else {
        std.debug.print("unknown mode {s}\n", .{args[1]});
        std.process.exit(2);
    }
    try w.flush();
}
