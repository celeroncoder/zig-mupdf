//! Shared before/after library benchmark.
//!
//! One source file that compiles against every zig-mupdf commit since 938da453
//! (the API it needs from the base commit is openFromMemory, loadPage, getText,
//! search, toPixmap and toPng). Newer APIs (`Pixmap.toPngWith`, `mupdf.batch`)
//! are detected at compile time; on a build without them the op prints
//! {"op":..,"unsupported":true} instead of a timing.
//! benchmarks/before_after_pymupdf.py implements the same ops on PyMuPDF and
//! benchmarks/before_after.py runs all of them, alternating builds.
//!
//! Usage: mupdf-before-after-bench <op> <pdf> [--iters N] [--page N] [--scale S]
//!            [--needle WORD] [--threads T] [--encode none|png|fast]
//!
//!   open        openFromMemory + page count + close
//!   text_page   loadPage + getText on an already-open document
//!   text_all    open + getText of every page + close (sequential)
//!   search      search every page of an already-open document for --needle
//!   render      per iteration: open, then time loadPage + toPixmap(--scale)
//!               ("render") and the --encode step ("encode") separately
//!   batch_text  all pages' text, open included. --threads 0 is the plain
//!               sequential loop; T > 0 uses mupdf.batch.textAll (max_threads T)
//!   batch_render  same for rendering every page at 1x, no encode
//!   hash        SHA-256 of every page's pixmap samples at --scale
//!
//! Output: one JSON line with median/min/max/p95 ms, CPU ms per iteration
//! (user + system from getrusage, all threads) and peak RSS of the process.

const std = @import("std");
const mupdf = @import("mupdf");

const alloc = std.heap.c_allocator;
const magic = "application/pdf";

const has_batch = @hasDecl(mupdf, "batch");
const has_fast_png = @hasDecl(mupdf.Pixmap, "toPngWith");

const Op = enum { open, text_page, text_all, search, render, batch_text, batch_render, hash };
const Encode = enum { none, png, fast };

const Args = struct {
    op: Op,
    path: []const u8,
    iters: usize = 20,
    page: i32 = 0,
    scale: f32 = 2.0,
    needle: []const u8 = "the",
    threads: usize = 0,
    encode: Encode = .png,
};

fn lessThan(_: void, a: f64, b: f64) bool {
    return a < b;
}

fn cpuMs() f64 {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    const u = @as(f64, @floatFromInt(ru.utime.sec)) * 1e3 + @as(f64, @floatFromInt(ru.utime.usec)) / 1e3;
    const s = @as(f64, @floatFromInt(ru.stime.sec)) * 1e3 + @as(f64, @floatFromInt(ru.stime.usec)) / 1e3;
    return u + s;
}

fn maxRssKb() i64 {
    return std.posix.getrusage(std.posix.rusage.SELF).maxrss;
}

fn quiet(ctx: *mupdf.Context) void {
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, null, null);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, null, null);
}

/// Timings of one iteration: total, plus the two render phases.
const Sample = struct { total: f64, render: f64 = 0, encode: f64 = 0, bytes: usize = 0 };

fn ns2ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

const Bench = struct {
    a: Args,
    data: []const u8,
    ctx: *mupdf.Context,
    doc: ?mupdf.Document = null,

    fn once(self: *Bench) !Sample {
        const a = self.a;
        var t = try std.time.Timer.start();
        switch (a.op) {
            .open => {
                var doc = try mupdf.Document.openFromMemory(self.ctx, self.data, magic);
                _ = try doc.pageCount();
                doc.deinit();
                return .{ .total = ns2ms(t.read()) };
            },
            .text_page => {
                var page = try self.doc.?.loadPage(a.page);
                defer page.deinit();
                const text = try page.getText(alloc);
                defer alloc.free(text);
                return .{ .total = ns2ms(t.read()), .bytes = text.len };
            },
            .text_all => {
                var doc = try mupdf.Document.openFromMemory(self.ctx, self.data, magic);
                defer doc.deinit();
                var bytes: usize = 0;
                const n = try doc.pageCount();
                var i: i32 = 0;
                while (i < n) : (i += 1) {
                    var page = try doc.loadPage(i);
                    defer page.deinit();
                    const text = try page.getText(alloc);
                    bytes += text.len;
                    alloc.free(text);
                }
                return .{ .total = ns2ms(t.read()), .bytes = bytes };
            },
            .search => {
                var doc = &self.doc.?;
                var hits: usize = 0;
                const n = try doc.pageCount();
                var i: i32 = 0;
                while (i < n) : (i += 1) {
                    var page = try doc.loadPage(i);
                    defer page.deinit();
                    const h = try page.search(a.needle, alloc);
                    hits += h.len;
                    alloc.free(h);
                }
                return .{ .total = ns2ms(t.read()), .bytes = hits };
            },
            .render => {
                // A fresh document per iteration, as a server request would see
                // it: decoded images are not reused from the previous iteration.
                var doc = try mupdf.Document.openFromMemory(self.ctx, self.data, magic);
                defer doc.deinit();
                t.reset();
                var page = try doc.loadPage(a.page);
                defer page.deinit();
                var pix = try page.toPixmap(a.scale, 0);
                defer pix.deinit();
                const t_render = t.read();
                var bytes: usize = @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
                switch (a.encode) {
                    .none => {},
                    .png => {
                        const out = try pix.toPng(alloc);
                        bytes = out.len;
                        alloc.free(out);
                    },
                    .fast => {
                        if (comptime has_fast_png) {
                            const out = try pix.toPngWith(alloc, .{ .compression = .fast });
                            bytes = out.len;
                            alloc.free(out);
                        } else return error.Unsupported;
                    },
                }
                const t_total = t.read();
                return .{ .total = ns2ms(t_total), .render = ns2ms(t_render), .encode = ns2ms(t_total - t_render), .bytes = bytes };
            },
            .batch_text, .batch_render => {
                const bytes = if (a.threads == 0) try self.sequentialAll() else try self.batchAll();
                return .{ .total = ns2ms(t.read()), .bytes = bytes };
            },
            .hash => unreachable,
        }
    }

    /// The pre-batch way: one context, one document, a plain page loop.
    fn sequentialAll(self: *Bench) !usize {
        var doc = try mupdf.Document.openFromMemory(self.ctx, self.data, magic);
        defer doc.deinit();
        var bytes: usize = 0;
        const n = try doc.pageCount();
        var i: i32 = 0;
        while (i < n) : (i += 1) {
            var page = try doc.loadPage(i);
            defer page.deinit();
            if (self.a.op == .batch_text) {
                const text = try page.getText(alloc);
                bytes += text.len;
                alloc.free(text);
            } else {
                var pix = try page.toPixmap(1.0, 0);
                defer pix.deinit();
                bytes += @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
            }
        }
        return bytes;
    }

    fn batchAll(self: *Bench) !usize {
        if (comptime has_batch) {
            const opts = mupdf.batch.Options{ .max_threads = self.a.threads, .quiet = true };
            var result = if (self.a.op == .batch_text)
                try mupdf.batch.textAll(alloc, self.data, magic, opts)
            else
                try mupdf.batch.renderAll(alloc, self.data, magic, opts);
            defer result.deinit();
            if (result.failedCount() != 0) return error.PagesFailed;
            var bytes: usize = 0;
            for (result.pages) |p| bytes += p.data.?.len;
            return bytes;
        } else return error.Unsupported;
    }
};

fn parseArgs() !Args {
    var it = std.process.args();
    _ = it.skip();
    const op_name = it.next() orelse return error.MissingOp;
    var a = Args{
        .op = std.meta.stringToEnum(Op, op_name) orelse return error.UnknownOp,
        .path = it.next() orelse return error.MissingPdf,
    };
    while (it.next()) |flag| {
        const v = it.next() orelse return error.MissingValue;
        if (std.mem.eql(u8, flag, "--iters")) a.iters = @max(1, try std.fmt.parseInt(usize, v, 10)) else if (std.mem.eql(u8, flag, "--page")) a.page = try std.fmt.parseInt(i32, v, 10) else if (std.mem.eql(u8, flag, "--scale")) a.scale = try std.fmt.parseFloat(f32, v) else if (std.mem.eql(u8, flag, "--needle")) a.needle = v else if (std.mem.eql(u8, flag, "--threads")) a.threads = try std.fmt.parseInt(usize, v, 10) else if (std.mem.eql(u8, flag, "--encode")) a.encode = std.meta.stringToEnum(Encode, v) orelse return error.BadEncode else return error.UnknownFlag;
    }
    return a;
}

fn hashAll(ctx: *mupdf.Context, data: []const u8, scale: f32, out: std.fs.File) !void {
    var doc = try mupdf.Document.openFromMemory(ctx, data, magic);
    defer doc.deinit();
    const n = try doc.pageCount();
    var buf: [256]u8 = undefined;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        var page = try doc.loadPage(i);
        defer page.deinit();
        var pix = try page.toPixmap(scale, 0);
        defer pix.deinit();
        const len = @as(usize, @intCast(pix.stride())) * @as(usize, @intCast(pix.height()));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pix.samples()[0..len], &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try out.writeAll(try std.fmt.bufPrint(&buf, "{{\"page\":{d},\"w\":{d},\"h\":{d},\"n\":{d},\"sha256\":\"{s}\"}}\n", .{ i, pix.width(), pix.height(), pix.components(), &hex }));
    }
}

pub fn main() !void {
    const a = try parseArgs();
    const out = std.fs.File.stdout();
    var buf: [640]u8 = undefined;

    const unsupported = switch (a.op) {
        .render => a.encode == .fast and !has_fast_png,
        .batch_text, .batch_render => a.threads > 0 and !has_batch,
        else => false,
    };
    if (unsupported) {
        try out.writeAll(try std.fmt.bufPrint(&buf, "{{\"op\":\"{s}\",\"unsupported\":true}}\n", .{@tagName(a.op)}));
        return;
    }

    const data = try std.fs.cwd().readFileAlloc(alloc, a.path, 1 << 30);
    defer alloc.free(data);

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    quiet(&ctx);

    if (a.op == .hash) return hashAll(&ctx, data, a.scale, out);

    var b = Bench{ .a = a, .data = data, .ctx = &ctx };
    if (a.op == .text_page or a.op == .search) b.doc = try mupdf.Document.openFromMemory(&ctx, data, magic);
    defer if (b.doc) |*d| d.deinit();

    for (0..3) |_| _ = try b.once(); // warm-up

    const totals = try alloc.alloc(f64, a.iters);
    defer alloc.free(totals);
    const renders = try alloc.alloc(f64, a.iters);
    defer alloc.free(renders);
    const encodes = try alloc.alloc(f64, a.iters);
    defer alloc.free(encodes);
    var bytes: usize = 0;
    const cpu0 = cpuMs();
    for (0..a.iters) |i| {
        const s = try b.once();
        totals[i] = s.total;
        renders[i] = s.render;
        encodes[i] = s.encode;
        bytes = s.bytes;
    }
    const cpu = (cpuMs() - cpu0) / @as(f64, @floatFromInt(a.iters));
    std.mem.sort(f64, totals, {}, lessThan);
    std.mem.sort(f64, renders, {}, lessThan);
    std.mem.sort(f64, encodes, {}, lessThan);
    const n = a.iters;
    try out.writeAll(try std.fmt.bufPrint(&buf, "{{\"op\":\"{s}\",\"iterations\":{d},\"median_ms\":{d:.4},\"min_ms\":{d:.4},\"max_ms\":{d:.4},\"p95_ms\":{d:.4},\"render_ms\":{d:.4},\"encode_ms\":{d:.4},\"cpu_ms\":{d:.4},\"maxrss_kb\":{d},\"bytes\":{d},\"pdf_bytes\":{d}}}\n", .{
        @tagName(a.op), n, totals[n / 2], totals[0], totals[n - 1], totals[(n * 95) / 100], renders[n / 2], encodes[n / 2], cpu, maxRssKb(), bytes, data.len,
    }));
}
