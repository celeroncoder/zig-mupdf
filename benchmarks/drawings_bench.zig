//! hasDrawings / countDrawings parity and timing tool.
//!
//! Pairs with benchmarks/drawings_parity.py (PyMuPDF side).
//!
//!   zig build bench-drawings -- list <file>...
//!       One line per page: "<file>\t<page>\t<has>\t<count>"
//!       (has = 0/1, count = len(get_drawings()); "ERR" when the call fails,
//!       "LOCKED" when the document needs a password: set DRAWINGS_PASSWORD).
//!   zig build bench-drawings -- time <file> <page> [iterations]
//!       Median per-call time of hasDrawings and countDrawings on an already
//!       loaded page, as JSON lines.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

fn quiet(_: ?*anyopaque, _: [*c]const u8) callconv(.c) void {}

fn list(ctx: *mupdf.Context, path: []const u8, out: anytype) !void {
    const path_z = try alloc.dupeZ(u8, path);
    defer alloc.free(path_z);
    var doc = mupdf.Document.open(ctx, path_z) catch {
        try out.print("{s}\t-1\tOPEN_ERR\tOPEN_ERR\n", .{path});
        return;
    };
    defer doc.deinit();
    if (doc.needsPassword() catch false) {
        const pw = std.posix.getenv("DRAWINGS_PASSWORD") orelse "";
        if (!(doc.authenticate(pw) catch false)) {
            try out.print("{s}\t-1\tLOCKED\tLOCKED\n", .{path});
            return;
        }
    }
    const n = doc.pageCount() catch 0;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        var page = doc.loadPage(i) catch {
            try out.print("{s}\t{d}\tERR\tERR\n", .{ path, i });
            continue;
        };
        defer page.deinit();
        try out.print("{s}\t{d}\t", .{ path, i });
        if (page.hasDrawings()) |has| try out.print("{d}\t", .{@intFromBool(has)}) else |_| try out.print("ERR\t", .{});
        if (page.countDrawings()) |cnt| try out.print("{d}\n", .{cnt}) else |_| try out.print("ERR\n", .{});
    }
}

fn median(samples: []u64) f64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[samples.len / 2])) / 1e6;
}

fn time(ctx: *mupdf.Context, path: []const u8, page_num: i32, iterations: usize, out: anytype) !void {
    const path_z = try alloc.dupeZ(u8, path);
    defer alloc.free(path_z);
    var doc = try mupdf.Document.open(ctx, path_z);
    defer doc.deinit();
    var page = try doc.loadPage(page_num);
    defer page.deinit();

    const samples = try alloc.alloc(u64, iterations);
    defer alloc.free(samples);

    // Warm the resource store (fonts, XObjects) like a long-running server would.
    _ = try page.hasDrawings();
    _ = try page.countDrawings();

    var has: bool = false;
    for (samples) |*s| {
        var t = try std.time.Timer.start();
        has = try page.hasDrawings();
        s.* = t.read();
    }
    try out.print("{{\"op\":\"hasDrawings\",\"result\":{},\"median_ms\":{d:.4},\"iterations\":{d}}}\n", .{ has, median(samples), iterations });

    var count: usize = 0;
    for (samples) |*s| {
        var t = try std.time.Timer.start();
        count = try page.countDrawings();
        s.* = t.read();
    }
    try out.print("{{\"op\":\"countDrawings\",\"result\":{d},\"median_ms\":{d:.4},\"iterations\":{d}}}\n", .{ count, median(samples), iterations });
}

pub fn main() !void {
    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);
    if (args.len < 3) {
        std.debug.print("usage: {s} list <file>... | time <file> <page> [iterations]\n", .{args[0]});
        return error.InvalidArguments;
    }

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    mupdf.c.c.fz_set_error_callback(ctx.ptr, quiet, null);
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, quiet, null);

    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    const out = &w.interface;
    defer out.flush() catch {};

    if (std.mem.eql(u8, args[1], "list")) {
        for (args[2..]) |path| try list(&ctx, path, out);
    } else if (std.mem.eql(u8, args[1], "time")) {
        const page = if (args.len > 3) try std.fmt.parseInt(i32, args[3], 10) else 0;
        const iterations = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 200;
        try time(&ctx, args[2], page, iterations, out);
    } else return error.InvalidArguments;
}
