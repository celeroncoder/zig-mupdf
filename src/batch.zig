//! Parallel batch operations: fan pages out across worker threads.
//!
//! Extracting text from (or rendering) every page of a document is
//! embarrassingly parallel, and MuPDF contexts are independent of one another,
//! so a batch can use every CPU core. A GIL-bound binding such as PyMuPDF runs
//! the same loop on one core.
//!
//! ## Thread-safety model
//!
//! Every worker thread creates its own independent `Context` and opens its
//! own `Document` with `openDocumentFromMemory`. That open borrows the
//! caller's bytes instead of copying them, so all workers read the same
//! buffer; MuPDF never writes to it, and the batch joins every thread and
//! closes every document before it returns. The contexts share no MuPDF
//! state, so the shared-store cross-document key race described in
//! `context.zig` cannot happen. The price is one extra open per worker (a few
//! ms on a PDF that needs xref repair, negligible on a clean one).
//!
//! Because each worker needs the document *bytes*, batch operations take the
//! raw file data instead of an opened `Document`: a `Document` must not be
//! used from more than one thread, and its bytes cannot be recovered from the
//! handle. Use `textAllFile` to go straight from a path.
//!
//! ## Scheduling
//!
//! Workers claim pages one at a time from a shared atomic counter, so an
//! expensive page does not hold up a fixed share of the document. The calling
//! thread is one of the workers; it reuses the document it opened to count the
//! pages. If a worker thread cannot be spawned, or cannot open the document,
//! the batch simply runs with fewer workers.
//!
//! ## Ordering and error policy
//!
//! `BatchResult.pages` is always in page order, whichever thread finished
//! first. A page that fails to load, extract or render gets an `err` entry and
//! the batch carries on with the remaining pages. Only failures that affect
//! the whole document (it does not open, needs a password, has a broken page
//! tree, the range is invalid) fail the call.
//!
//! ## Example
//!
//! ```zig
//! const mupdf = @import("mupdf");
//!
//! var result = try mupdf.batch.textAllFile(alloc, "book.pdf", .{});
//! defer result.deinit();
//! for (result.pages) |p| {
//!     if (p.data) |text| {
//!         std.debug.print("page {d}: {d} bytes\n", .{ p.page, text.len });
//!     } else {
//!         std.debug.print("page {d}: {s}\n", .{ p.page, mupdf.formatError(p.err.?) });
//!     }
//! }
//! ```

const std = @import("std");
const c = @import("c.zig");
const Error = @import("error.zig").Error;
const Context = @import("context.zig").Context;
const Document = @import("document.zig").Document;
const CancelToken = @import("cancel.zig").CancelToken;

/// Hard cap on worker threads, regardless of CPU count or `Options.max_threads`.
pub const max_threads_cap: usize = 64;

/// Smallest resource store a worker context is given, whatever
/// `Options.max_store` divides down to.
pub const min_store_per_thread: usize = 16 << 20;

/// Options for batch operations.
pub const Options = struct {
    /// First page to process (0-based, inclusive).
    start: i32 = 0,
    /// One past the last page to process (0-based, exclusive). Null means
    /// "through the last page"; values past the end are clamped to it.
    end: ?i32 = null,
    /// Maximum number of worker threads, including the calling thread.
    /// 0 = one per CPU core. Always capped at the number of pages and at
    /// `max_threads_cap`.
    max_threads: usize = 0,
    /// Render scale for `renderAll` (1.0 = 72 dpi). Ignored by `textAll`.
    scale: f32 = 1.0,
    /// Password for encrypted documents.
    password: ?[]const u8 = null,
    /// Total MuPDF resource store budget in bytes (decoded images, fonts),
    /// split evenly across the worker contexts with a floor of
    /// `min_store_per_thread` each.
    max_store: usize = Context.default_store_size,
    /// Drop MuPDF's warning/error messages instead of printing them to
    /// stderr. Every worker opens the document, so a file that needs repair
    /// otherwise prints its warnings once per worker.
    quiet: bool = false,
    /// Open with the handler of the declared type (`magic`) only, instead of
    /// letting MuPDF pick one from the content; see
    /// `OpenOptions.strict_format`. With `magic = "application/pdf"` only
    /// PDFs open.
    strict_format: bool = false,
    /// Stops the whole batch when it fires: pages being processed are
    /// interrupted, no further page is started, and the call fails with
    /// `error.Timeout` or `error.Aborted` instead of returning a result.
    /// Every worker gets its own token linked to this one, so one `cancel()`
    /// or `Watchdog` deadline covers all threads. The token must outlive the
    /// call; it is not attached to anything afterwards.
    cancel: ?*CancelToken = null,
};

/// One page's batch outcome.
///
/// Exactly one of `data` and `err` is set. `data` is owned by the result's
/// allocator:
/// - `textAll`: the page's plain text as UTF-8.
/// - `renderAll`: tightly packed RGB samples, `width * height * components`
///   bytes with no row padding.
pub const PageOutcome = struct {
    /// 0-based page number.
    page: i32,
    data: ?[]u8 = null,
    /// Pixmap dimensions (`renderAll` only; 0 for text).
    width: u32 = 0,
    height: u32 = 0,
    components: u32 = 0,
    /// Why this page failed, when `data` is null.
    err: ?Error = null,
};

/// Ordered result of a batch operation. Free with `deinit`.
pub const BatchResult = struct {
    allocator: std.mem.Allocator,
    /// One entry per page in [start, end), in page order.
    pages: []PageOutcome,
    /// Total pages in the document (not just the requested range).
    page_count: i32,
    /// Number of threads that processed pages, including the calling thread.
    threads_used: usize,

    const Self = @This();

    /// Free all page data and the outcome array.
    pub fn deinit(self: *Self) void {
        for (self.pages) |p| {
            if (p.data) |d| self.allocator.free(d);
        }
        self.allocator.free(self.pages);
        self.pages = &.{};
    }

    /// Number of pages that succeeded.
    pub fn okCount(self: Self) usize {
        var n: usize = 0;
        for (self.pages) |p| {
            if (p.data != null) n += 1;
        }
        return n;
    }

    /// Number of pages that failed.
    pub fn failedCount(self: Self) usize {
        return self.pages.len - self.okCount();
    }

    /// Outcome for a document page number, or null if it is outside the
    /// processed range.
    pub fn get(self: Self, page: i32) ?*const PageOutcome {
        if (self.pages.len == 0) return null;
        const first = self.pages[0].page;
        if (page < first) return null;
        const idx: usize = @intCast(page - first);
        if (idx >= self.pages.len) return null;
        return &self.pages[idx];
    }
};

/// Extract plain text from a page range in parallel.
///
/// `data` holds the raw bytes of the document and `magic` its MIME type or
/// file extension (e.g. `"application/pdf"`), as for
/// `Document.openFromMemory`. `data` is borrowed by every worker, not copied:
/// it must stay valid and unmodified until the call returns, and can be freed
/// right after (the result does not point into it).
///
/// Each page's text is byte-identical to `Page.getText` on that page.
///
/// `allocator` does not need to be thread-safe: worker threads reach it
/// through a mutex.
pub fn textAll(
    allocator: std.mem.Allocator,
    data: []const u8,
    magic: []const u8,
    opts: Options,
) Error!BatchResult {
    return runBatch(allocator, data, magic, opts, .text);
}

/// Render a page range to RGB pixmaps in parallel (no PNG encoding).
///
/// Each outcome's `data` holds `width * height * components` bytes of tightly
/// packed RGB samples (`components` = 3) at `opts.scale`. A full document at
/// scale 1 is roughly 1.4 MB per US Letter page; use `start`/`end` to bound
/// memory on large documents.
pub fn renderAll(
    allocator: std.mem.Allocator,
    data: []const u8,
    magic: []const u8,
    opts: Options,
) Error!BatchResult {
    return runBatch(allocator, data, magic, opts, .render);
}

/// Read `path` and run `textAll` on its bytes. The format is taken from the
/// file extension (PDF if there is none).
pub fn textAllFile(allocator: std.mem.Allocator, path: []const u8, opts: Options) Error!BatchResult {
    const data = try readFile(allocator, path);
    defer allocator.free(data);
    return textAll(allocator, data, magicForPath(path), opts);
}

/// Read `path` and run `renderAll` on its bytes. The format is taken from the
/// file extension (PDF if there is none).
pub fn renderAllFile(allocator: std.mem.Allocator, path: []const u8, opts: Options) Error!BatchResult {
    const data = try readFile(allocator, path);
    defer allocator.free(data);
    return renderAll(allocator, data, magicForPath(path), opts);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    return std.fs.cwd().readFileAlloc(allocator, path, std.math.maxInt(usize)) catch |e| switch (e) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.OpenFailed,
    };
}

fn magicForPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    return if (ext.len > 0) ext else ".pdf";
}

const Mode = enum { text, render };

/// State shared by the workers of one batch.
const Job = struct {
    data: []const u8,
    magic: []const u8,
    opts: Options,
    mode: Mode,
    outcomes: []PageOutcome,
    /// Resource store limit for each worker's context.
    store_per_thread: usize,
    /// Allocator for page data; mutex-wrapped when more than one thread runs.
    alloc: std.mem.Allocator,
    /// Next unclaimed index into `outcomes`.
    next: std.atomic.Value(usize) = .init(0),
    /// Threads that opened the document and processed pages.
    active: std.atomic.Value(usize) = .init(0),
};

/// Open the document on `ctx` (which must stay at a stable address) and
/// unlock it if it is encrypted.
fn openForBatch(ctx: *Context, data: []const u8, magic: []const u8, opts: Options) Error!Document {
    if (opts.quiet) {
        c.c.fz_set_warning_callback(ctx.ptr, null, null);
        c.c.fz_set_error_callback(ctx.ptr, null, null);
    }
    var doc = try Document.openFromMemoryWith(ctx, data, .{ .magic = magic, .strict_format = opts.strict_format });
    errdefer doc.deinit();
    if (try doc.needsPassword()) {
        const password = opts.password orelse return Error.NeedsPassword;
        if (!try doc.authenticate(password)) return Error.InvalidPassword;
    }
    return doc;
}

fn runBatch(
    allocator: std.mem.Allocator,
    data: []const u8,
    magic: []const u8,
    opts: Options,
    mode: Mode,
) Error!BatchResult {
    // Open on the calling thread first: this validates the bytes, the password
    // and the range before any thread is spawned, and the calling thread then
    // keeps this document to process its own share of the pages.
    const thread_limit = @min(max_threads_cap, if (opts.max_threads > 0) opts.max_threads else std.Thread.getCpuCount() catch 1);
    const store_per_thread = @max(opts.max_store / thread_limit, min_store_per_thread);

    if (opts.cancel) |parent| try parent.check();

    var ctx = try Context.initWithOptions(null, null, store_per_thread);
    defer ctx.deinit();
    // This thread's own token, fired by the caller's (see Options.cancel).
    var token = CancelToken{};
    if (opts.cancel) |parent| {
        parent.link(&token);
        ctx.setCancelToken(&token);
    }
    defer if (opts.cancel) |parent| parent.unlink(&token);
    var doc = try openForBatch(&ctx, data, magic, opts);
    defer doc.deinit();

    const count = try doc.pageCount();
    if (opts.start < 0) return Error.InvalidArgument;
    if (opts.start > count or (opts.start == count and count > 0)) return Error.PageOutOfRange;
    const end = @min(opts.end orelse count, count);
    if (end < opts.start) return Error.InvalidArgument;
    const n_pages: usize = @intCast(end - opts.start);

    const outcomes = allocator.alloc(PageOutcome, n_pages) catch return Error.OutOfMemory;
    errdefer allocator.free(outcomes);
    for (outcomes, 0..) |*o, i| {
        o.* = .{ .page = opts.start + @as(i32, @intCast(i)) };
    }

    const n_threads = @max(1, @min(thread_limit, n_pages));

    // From the first spawn until the last join the caller's allocator is only
    // used through this mutex, on every thread including this one.
    var locked = std.heap.ThreadSafeAllocator{ .child_allocator = allocator };
    var job = Job{
        .data = data,
        .magic = magic,
        .opts = opts,
        .mode = mode,
        .outcomes = outcomes,
        .store_per_thread = store_per_thread,
        .alloc = if (n_threads > 1) locked.allocator() else allocator,
    };

    var threads: [max_threads_cap - 1]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned < n_threads - 1) : (spawned += 1) {
        // If the OS refuses another thread, carry on with the ones we have.
        threads[spawned] = std.Thread.spawn(.{}, workerMain, .{&job}) catch break;
    }
    drain(&job, &doc);
    for (threads[0..spawned]) |t| t.join();

    if (opts.cancel) |parent| {
        if (parent.err()) |e| {
            for (outcomes) |o| {
                if (o.data) |d| allocator.free(d);
            }
            return e; // errdefer frees `outcomes`
        }
    }

    return .{
        .allocator = allocator,
        .pages = outcomes,
        .page_count = count,
        .threads_used = job.active.load(.monotonic),
    };
}

/// Spawned worker: own context, own document. A worker that cannot set up
/// just exits; the calling thread always drains, so no page is left behind.
fn workerMain(job: *Job) void {
    var ctx = Context.initWithOptions(null, null, job.store_per_thread) catch return;
    defer ctx.deinit();
    var token = CancelToken{};
    if (job.opts.cancel) |parent| {
        parent.link(&token);
        ctx.setCancelToken(&token);
    }
    defer if (job.opts.cancel) |parent| parent.unlink(&token);
    var doc = openForBatch(&ctx, job.data, job.magic, job.opts) catch return;
    defer doc.deinit();
    drain(job, &doc);
}

/// Claim and process pages until none are left. Each outcome slot is claimed
/// by exactly one thread, so slots are written without locking.
fn drain(job: *Job, doc: *Document) void {
    var did_work = false;
    while (true) {
        if (job.opts.cancel) |parent| {
            if (parent.isCancelled()) break; // the batch fails as a whole
        }
        const idx = job.next.fetchAdd(1, .monotonic);
        if (idx >= job.outcomes.len) break;
        did_work = true;
        const outcome = &job.outcomes[idx];
        processPage(job, doc, outcome) catch |e| {
            outcome.err = e;
        };
    }
    if (did_work) _ = job.active.fetchAdd(1, .monotonic);
}

fn processPage(job: *Job, doc: *Document, outcome: *PageOutcome) Error!void {
    var page = try doc.loadPage(outcome.page);
    defer page.deinit();

    switch (job.mode) {
        .text => outcome.data = try page.getText(job.alloc),
        .render => {
            var pix = try page.toPixmap(job.opts.scale, 0);
            defer pix.deinit();
            const w: usize = @intCast(pix.width());
            const h: usize = @intCast(pix.height());
            const n: usize = @intCast(pix.components());
            const row_len = w * n;
            if (row_len == 0 or h == 0) return Error.RenderFailed;

            const buf = job.alloc.alloc(u8, row_len * h) catch return Error.OutOfMemory;
            // Rows may be padded: copy row by row using the pixmap stride.
            const stride: usize = @intCast(pix.stride());
            const samples = pix.samples();
            for (0..h) |row| {
                @memcpy(buf[row * row_len ..][0..row_len], samples[row * stride ..][0..row_len]);
            }
            outcome.data = buf;
            outcome.width = @intCast(w);
            outcome.height = @intCast(h);
            outcome.components = @intCast(n);
        },
    }
}

// ============================================
// Unit Tests
// ============================================

const example_pdf_path = "examples/example.pdf";
const multipage_pdf_path = "tests/fixtures/multipage.pdf";
// Generated by scripts/repro/make_malformed_fixtures.py: 3 pages, the middle
// one cannot be loaded.
const broken_page_pdf_path = "tests/fixtures/malformed_broken_page.pdf";
// Generated by scripts/repro/make_encrypted_fixture.py: user password "secret".
const encrypted_pdf_path = "tests/fixtures/encrypted.pdf";

const test_magic = "application/pdf";

fn readTestFile(path: []const u8) ![]u8 {
    return std.fs.cwd().readFileAlloc(std.testing.allocator, path, 1 << 30);
}

/// Every page of `result` must equal single-threaded `Page.getText`.
fn expectMatchesSequentialText(data: []const u8, result: BatchResult) !void {
    const alloc = std.testing.allocator;
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try ctx.openDocumentFromMemory(data, test_magic);
    defer doc.deinit();

    for (result.pages) |p| {
        var page = try doc.loadPage(p.page);
        defer page.deinit();
        const seq_text = try page.getText(alloc);
        defer alloc.free(seq_text);
        try std.testing.expectEqualSlices(u8, seq_text, p.data.?);
    }
}

test "batch.textAll is in page order and byte-identical to sequential extraction" {
    const data = try readTestFile(example_pdf_path);
    defer std.testing.allocator.free(data);

    var result = try textAll(std.testing.allocator, data, test_magic, .{ .max_threads = 4, .quiet = true });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, @intCast(result.page_count)), result.pages.len);
    try std.testing.expect(result.pages.len > 4);
    try std.testing.expectEqual(@as(usize, 0), result.failedCount());
    try std.testing.expect(result.threads_used >= 2 and result.threads_used <= 4);
    for (result.pages, 0..) |p, i| {
        try std.testing.expectEqual(@as(i32, @intCast(i)), p.page);
        try std.testing.expect(p.err == null);
    }
    try expectMatchesSequentialText(data, result);
}

test "batch.textAll gives the same result for every thread count" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(example_pdf_path);
    defer alloc.free(data);

    var one = try textAll(alloc, data, test_magic, .{ .max_threads = 1, .end = 12, .quiet = true });
    defer one.deinit();
    try std.testing.expectEqual(@as(usize, 1), one.threads_used);
    try std.testing.expectEqual(@as(usize, 12), one.pages.len);

    for ([_]usize{ 2, 3, 8, 0 }) |n| {
        var many = try textAll(alloc, data, test_magic, .{ .max_threads = n, .end = 12, .quiet = true });
        defer many.deinit();
        try std.testing.expectEqual(one.pages.len, many.pages.len);
        for (one.pages, many.pages) |a, b| {
            try std.testing.expectEqual(a.page, b.page);
            try std.testing.expectEqualSlices(u8, a.data.?, b.data.?);
        }
    }
}

test "batch.textAll respects start/end and clamps end to the page count" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(multipage_pdf_path);
    defer alloc.free(data);

    var result = try textAll(alloc, data, test_magic, .{ .start = 1, .end = 3, .max_threads = 2 });
    defer result.deinit();
    try std.testing.expectEqual(@as(i32, 3), result.page_count);
    try std.testing.expectEqual(@as(usize, 2), result.pages.len);
    try std.testing.expectEqual(@as(i32, 1), result.pages[0].page);
    try std.testing.expectEqual(@as(i32, 2), result.pages[1].page);
    try expectMatchesSequentialText(data, result);

    // get() is addressed by document page number, not by index.
    try std.testing.expect(result.get(0) == null);
    try std.testing.expectEqual(@as(i32, 2), result.get(2).?.page);
    try std.testing.expect(result.get(3) == null);

    var clamped = try textAll(alloc, data, test_magic, .{ .start = 2, .end = 999 });
    defer clamped.deinit();
    try std.testing.expectEqual(@as(usize, 1), clamped.pages.len);
    try std.testing.expectEqual(@as(i32, 2), clamped.pages[0].page);

    var empty = try textAll(alloc, data, test_magic, .{ .start = 1, .end = 1 });
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.pages.len);
    try std.testing.expect(empty.get(1) == null);
}

test "batch.textAll rejects invalid ranges" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(multipage_pdf_path);
    defer alloc.free(data);

    try std.testing.expectError(Error.InvalidArgument, textAll(alloc, data, test_magic, .{ .start = -1 }));
    try std.testing.expectError(Error.InvalidArgument, textAll(alloc, data, test_magic, .{ .start = 2, .end = 1 }));
    try std.testing.expectError(Error.PageOutOfRange, textAll(alloc, data, test_magic, .{ .start = 3 }));
}

test "batch.textAll isolates a broken page and keeps the rest" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(broken_page_pdf_path);
    defer alloc.free(data);

    // Same outcome whether one thread or several hit the broken page.
    for ([_]usize{ 1, 3 }) |n| {
        var result = try textAll(alloc, data, test_magic, .{ .max_threads = n, .quiet = true });
        defer result.deinit();

        try std.testing.expectEqual(@as(usize, 3), result.pages.len);
        try std.testing.expectEqual(@as(usize, 2), result.okCount());
        try std.testing.expectEqual(@as(usize, 1), result.failedCount());

        try std.testing.expect(std.mem.indexOf(u8, result.pages[0].data.?, "Page one is fine") != null);
        try std.testing.expect(result.pages[0].err == null);
        try std.testing.expect(result.pages[1].data == null);
        try std.testing.expect(result.pages[1].err != null);
        try std.testing.expect(std.mem.indexOf(u8, result.pages[2].data.?, "Page three is fine") != null);
        for (result.pages, 0..) |p, i| try std.testing.expectEqual(@as(i32, @intCast(i)), p.page);
    }
}

test "batch.renderAll isolates a broken page and keeps the rest" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(broken_page_pdf_path);
    defer alloc.free(data);

    var result = try renderAll(alloc, data, test_magic, .{ .max_threads = 3, .scale = 0.25, .quiet = true });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.okCount());
    try std.testing.expect(result.pages[1].data == null and result.pages[1].err != null);
}

test "batch.textAll fails as a whole when the document cannot be opened" {
    const alloc = std.testing.allocator;
    const garbage = [_]u8{'x'} ** 256;
    try std.testing.expectError(Error.OpenFailed, textAll(alloc, &garbage, test_magic, .{ .quiet = true }));
    try std.testing.expectError(Error.OpenFailed, textAllFile(alloc, "tests/fixtures/does_not_exist.pdf", .{}));

    const bad_tree = try readTestFile("tests/fixtures/malformed_negative_count.pdf");
    defer alloc.free(bad_tree);
    try std.testing.expectError(Error.MupdfError, textAll(alloc, bad_tree, test_magic, .{ .quiet = true }));
}

test "batch.textAll authenticates encrypted documents on every worker" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(encrypted_pdf_path);
    defer alloc.free(data);

    try std.testing.expectError(Error.NeedsPassword, textAll(alloc, data, test_magic, .{}));
    try std.testing.expectError(Error.InvalidPassword, textAll(alloc, data, test_magic, .{ .password = "wrong" }));

    var result = try textAll(alloc, data, test_magic, .{ .password = "secret", .max_threads = 3 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), result.pages.len);
    try std.testing.expectEqual(@as(usize, 0), result.failedCount());
    for (result.pages, 0..) |p, i| {
        var want_buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "Secret page {d}", .{i + 1});
        try std.testing.expect(std.mem.indexOf(u8, p.data.?, want) != null);
    }
}

test "batch.textAllFile reads the document from a path" {
    var result = try textAllFile(std.testing.allocator, multipage_pdf_path, .{ .max_threads = 2 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), result.pages.len);
    try std.testing.expectEqual(@as(usize, 0), result.failedCount());
}

test "batch works with an allocator that is not thread-safe" {
    const data = try readTestFile(example_pdf_path);
    defer std.testing.allocator.free(data);

    // An arena has no locking of its own; the batch must serialise access.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var result = try textAll(arena.allocator(), data, test_magic, .{ .max_threads = 8, .quiet = true });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), result.failedCount());
    try expectMatchesSequentialText(data, result);
}

test "batch.renderAll returns ordered RGB buffers identical to sequential rendering" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(example_pdf_path);
    defer alloc.free(data);

    const scale: f32 = 0.5;
    var result = try renderAll(alloc, data, test_magic, .{ .max_threads = 4, .scale = scale, .end = 8, .quiet = true });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 8), result.pages.len);
    try std.testing.expectEqual(@as(usize, 0), result.failedCount());

    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try openForBatch(&ctx, data, test_magic, .{ .quiet = true });
    defer doc.deinit();

    for (result.pages, 0..) |p, i| {
        try std.testing.expectEqual(@as(i32, @intCast(i)), p.page);
        var page = try doc.loadPage(p.page);
        defer page.deinit();
        var pix = try page.toPixmap(scale, 0);
        defer pix.deinit();

        try std.testing.expectEqual(@as(u32, 3), p.components);
        try std.testing.expectEqual(@as(u32, @intCast(pix.width())), p.width);
        try std.testing.expectEqual(@as(u32, @intCast(pix.height())), p.height);
        const row_len: usize = p.width * p.components;
        try std.testing.expectEqual(row_len * p.height, p.data.?.len);
        const stride: usize = @intCast(pix.stride());
        for (0..p.height) |row| {
            try std.testing.expectEqualSlices(u8, pix.samples()[row * stride ..][0..row_len], p.data.?[row * row_len ..][0..row_len]);
        }
    }
}

test "batch threads shut down cleanly across repeated runs" {
    const alloc = std.testing.allocator;
    const data = try readTestFile(multipage_pdf_path);
    defer alloc.free(data);

    // Every run spawns and joins its own threads and contexts. A hung join
    // stalls the suite; a leaked page buffer fails the testing allocator.
    for (0..50) |_| {
        var result = try textAll(alloc, data, test_magic, .{ .max_threads = 3 });
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 0), result.failedCount());
        try std.testing.expect(result.threads_used >= 1 and result.threads_used <= 3);
    }
}
