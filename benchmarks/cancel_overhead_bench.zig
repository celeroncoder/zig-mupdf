//! What does a `CancelToken` cost when it never fires? (KHU-28)
//!
//! Times each page operation three ways on the same loaded page:
//!   none   no token on the context (MuPDF gets a NULL cookie)
//!   token  a token attached with `Context.setCancelToken`
//!   armed  attached, and armed on / disarmed from a `Watchdog` around every
//!          call, which is what the server's `--process-timeout-ms` does
//!
//! The three are interleaved call by call, so drift (CPU frequency, caches)
//! hits them equally, and the fastest of the rounds is reported for each:
//! the minimum is the measurement least disturbed by the machine.
//!
//! Usage: zig build bench-cancel -Doptimize=ReleaseFast -- <file> [page] [rounds]
//! Prints one JSON object per operation.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;

const Op = enum { text, text_pymupdf, search, render_1x, render_2x, has_drawings, count_drawings, count_images, image_info };

fn run(op: Op, page: *mupdf.Page) !u64 {
    switch (op) {
        .text => {
            const t = try page.getText(alloc);
            defer alloc.free(t);
            return t.len;
        },
        .text_pymupdf => {
            const t = try page.getTextAs(.text_pymupdf, alloc, mupdf.TextOptions.pymupdf);
            defer alloc.free(t);
            return t.len;
        },
        .search => {
            const hits = try page.search("the", alloc);
            defer alloc.free(hits);
            return hits.len;
        },
        .render_1x, .render_2x => {
            var pix = try page.toPixmap(if (op == .render_1x) 1 else 2, 0);
            defer pix.deinit();
            const len = @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
            return std.hash.Wyhash.hash(0, pix.samples()[0..len]);
        },
        .has_drawings => return @intFromBool(try page.hasDrawings()),
        .count_drawings => return try page.countDrawings(),
        .count_images => return try page.countImages(),
        .image_info => {
            var list = try page.getImageInfo(alloc, .{});
            defer list.deinit();
            return list.items.len;
        },
    }
}

const Config = enum { none, token, armed };

pub fn main() !void {
    var args = std.process.args();
    _ = args.skip();
    const path = args.next() orelse return error.MissingFile;
    const page_num = if (args.next()) |s| try std.fmt.parseInt(i32, s, 10) else 0;
    const rounds = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 200;

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var doc = try ctx.openDocument(path);
    defer doc.deinit();
    var page = try doc.loadPage(page_num);
    defer page.deinit();

    var token = mupdf.CancelToken{};
    var watchdog = mupdf.Watchdog{};
    try watchdog.start();
    defer watchdog.stop();

    var out_buf: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&out_buf);
    const w = &stdout.interface;

    inline for (comptime std.enums.values(Op)) |op| {
        var best = [_]u64{std.math.maxInt(u64)} ** 3;
        var results = [_]u64{0} ** 3;
        // Warm MuPDF's caches before measuring.
        for (0..3) |_| _ = try run(op, &page);

        var timer = try std.time.Timer.start();
        for (0..rounds) |_| {
            inline for (comptime std.enums.values(Config), 0..) |config, i| {
                ctx.setCancelToken(if (config == .none) null else &token);
                timer.reset();
                if (config == .armed) watchdog.arm(&token, 30 * std.time.ns_per_s);
                results[i] = try run(op, &page);
                if (config == .armed) watchdog.disarm(&token);
                best[i] = @min(best[i], timer.read());
            }
        }
        ctx.setCancelToken(null);
        if (results[0] != results[1] or results[0] != results[2]) return error.ResultsDiffer;

        const base: f64 = @floatFromInt(best[0]);
        try w.print("{{\"file\":\"{s}\",\"page\":{d},\"op\":\"{s}\",\"rounds\":{d},\"none_us\":{d:.2},\"token_us\":{d:.2},\"armed_us\":{d:.2},\"token_overhead_pct\":{d:.2},\"armed_overhead_pct\":{d:.2}}}\n", .{
            std.fs.path.basename(path),                           page_num,
            @tagName(op),                                         rounds,
            base / 1e3,                                           @as(f64, @floatFromInt(best[1])) / 1e3,
            @as(f64, @floatFromInt(best[2])) / 1e3,               (@as(f64, @floatFromInt(best[1])) - base) / base * 100,
            (@as(f64, @floatFromInt(best[2])) - base) / base * 100,
        });
        try w.flush();
    }
}
