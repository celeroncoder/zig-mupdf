//! Per-phase open/render benchmark: times each step of
//! "open from memory -> load page -> rasterize" separately, with no PNG encode.
//!
//! Mirrors benchmarks/open_render_benchmark.py (PyMuPDF) phase for phase:
//!   open    - Document.openFromMemory + page count
//!   load    - load one page
//!   render  - rasterize the page at `scale` to a raw RGB pixmap
//!   close   - drop pixmap, page and document
//!   total   - all of the above
//!
//! Usage: zig build bench-open-render -- [pdf] [iterations] [page] [scale] [copy]
//! Passing `copy` as the fifth argument times Document.openFromMemoryCopy instead.
//! Prints one JSON object per phase, then one with the SHA-256 of the pixmap
//! samples so two builds can be compared bit for bit.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

const phases = [_][]const u8{ "open", "load", "render", "close", "total" };

fn lessThan(_: void, a: f64, b: f64) bool {
    return a < b;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

const Sample = [phases.len]f64;

fn runOnce(ctx: *mupdf.Context, data: []const u8, page_num: i32, scale: f32, copy: bool, digest: ?*[32]u8) !Sample {
    var t = try std.time.Timer.start();

    var doc = if (copy and @hasDecl(mupdf.Document, "openFromMemoryCopy"))
        try mupdf.Document.openFromMemoryCopy(ctx, data, "application/pdf")
    else
        try mupdf.Document.openFromMemory(ctx, data, "application/pdf");
    _ = try doc.pageCount();
    const t_open = t.read();

    var page = try doc.loadPage(page_num);
    const t_load = t.read();

    var pix = try page.toPixmap(scale, 0);
    const t_render = t.read();

    if (digest) |d| {
        const len = @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
        std.crypto.hash.sha2.Sha256.hash(pix.samples()[0..len], d, .{});
        t.reset();
        pix.deinit();
        page.deinit();
        doc.deinit();
        return .{ ms(t_open), ms(t_load - t_open), ms(t_render - t_load), ms(t.read()), 0 };
    }

    pix.deinit();
    page.deinit();
    doc.deinit();
    const t_close = t.read();

    return .{ ms(t_open), ms(t_load - t_open), ms(t_render - t_load), ms(t_close - t_render), ms(t_close) };
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.skip();
    const path = args.next() orelse "examples/example.pdf";
    const iters = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 20;
    const page = if (args.next()) |s| try std.fmt.parseInt(i32, s, 10) else 0;
    const scale = if (args.next()) |s| try std.fmt.parseFloat(f32, s) else 2.0;
    const copy = if (args.next()) |s| std.mem.eql(u8, s, "copy") else false;
    if (iters == 0) return error.InvalidArgument;

    const data = try std.fs.cwd().readFileAlloc(alloc, path, 1 << 30);
    defer alloc.free(data);

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, null, null);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, null, null);

    for (0..3) |_| _ = try runOnce(&ctx, data, page, scale, copy, null); // warm-up

    const samples = try alloc.alloc(Sample, iters);
    defer alloc.free(samples);
    for (samples) |*s| s.* = try runOnce(&ctx, data, page, scale, copy, null);

    var digest: [32]u8 = undefined;
    _ = try runOnce(&ctx, data, page, scale, copy, &digest);

    const out = std.fs.File.stdout();
    var buf: [512]u8 = undefined;
    const col = try alloc.alloc(f64, iters);
    defer alloc.free(col);
    for (phases, 0..) |name, i| {
        var sum: f64 = 0;
        for (samples, col) |s, *v| {
            v.* = s[i];
            sum += s[i];
        }
        std.mem.sort(f64, col, {}, lessThan);
        const line = try std.fmt.bufPrint(&buf, "{{\"op\":\"{s}\",\"iterations\":{d},\"median_ms\":{d:.4},\"mean_ms\":{d:.4},\"p95_ms\":{d:.4},\"min_ms\":{d:.4}}}\n", .{
            name, iters, col[iters / 2], sum / @as(f64, @floatFromInt(iters)), col[(iters * 95) / 100], col[0],
        });
        try out.writeAll(line);
    }
    const hex = std.fmt.bytesToHex(digest, .lower);
    const line = try std.fmt.bufPrint(&buf, "{{\"op\":\"pixels\",\"pdf_bytes\":{d},\"sha256\":\"{s}\"}}\n", .{ data.len, &hex });
    try out.writeAll(line);
}
