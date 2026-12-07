//! zig-mupdf HTTP Server (optimized)
//!
//! Usage:
//!   zig build run-server -Doptimize=ReleaseFast -- [port] [--workers N]
//!   curl http://localhost:8080/health
//!   curl -X POST -F "file=@doc.pdf" http://localhost:8080/info
//!
//! License: this binary statically links MuPDF (AGPL-3.0). Offering it as a
//! network service obliges you to provide its complete source to its users
//! (AGPL section 13) unless you hold an Artifex commercial license.
//!
//! Concurrency model: the main thread runs a non-blocking poll() loop that
//! accepts connections and reads each request in full (with deadlines and size
//! limits). Only complete requests are pushed to a bounded queue, which a
//! fixed pool of worker threads (default: one per CPU) drains. Idle or slow
//! clients therefore never occupy a worker. Each worker owns its own
//! `fz_context`, so no MuPDF context is ever shared by threads. By default the
//! worker contexts are fully independent (separate resource stores); with
//! `--shared-store` they are clones of one lock-enabled base context and share
//! the store and caches. Independent is the default because MuPDF 1.28's shared
//! store compares un-hashed keys across documents, which can read another
//! thread's document while it is being dropped or repaired (see VERIFICATION.md).
//!
//! `/text-all` extracts every page of the upload and fans the pages out over
//! extra threads with `mupdf.batch` (each with its own independent context).
//! Those extra threads come from one server-wide budget (`--batch-threads`,
//! default: CPU count), so concurrent `/text-all` requests share the cores
//! instead of each spawning a full set; a request that finds the budget used
//! up still runs, on its worker thread alone. Pages whose text the worker's
//! document cache already holds are not extracted again (see DocCache).
//!
//! Untrusted uploads: three switches bound what a hostile file can do
//! (docs/PROCESSING_LIMITS.md has the details and the measurements).
//!
//! `--process-timeout-ms N` (default 30000, 0 = off) is a per-request
//! processing deadline. Each worker has a `mupdf.CancelToken` on its context
//! and one `mupdf.Watchdog` thread expires it N ms after the worker picked
//! the request up; MuPDF then stops interpreting the page and the client gets
//! `422 Unprocessable Entity` with `{"error":"Processing deadline exceeded"}`
//! (422, like the other "this document cannot be processed" answers, and not
//! 503, which this server uses for "busy, try again": retrying the same file
//! would only burn the deadline again). The worker, its context and its
//! document cache carry on; the document is dropped from the cache.
//!
//! The deadline is cooperative (see `mupdf.CancelToken`): MuPDF polls it
//! between page operators, not inside one of them. Opening or repairing a
//! document, decoding one image, filling or stroking one path, painting one
//! shading and laying out an EPUB/HTML document all run to their end first.
//! `--stuck-exit-ms M` (default 60000, 0 = never) covers that: when a worker
//! is still busy M ms after its deadline fired, the server logs it and exits
//! with status 70, so that a supervisor restarts it instead of a core
//! staying pinned for good. Requests in flight on other workers are lost
//! with it. Run the server under a supervisor (systemd `Restart=always`, a
//! container restart policy), or pass `--stuck-exit-ms 0` to keep it running
//! with one worker fewer.
//!
//! `--pdf-only` opens uploads with MuPDF's PDF parser and nothing else.
//! Without it MuPDF picks the format from the content, so a file sent as
//! `application/pdf` may be an XPS, SVG, EPUB, HTML page, Office file, comic
//! archive or image and is processed as such; with it those get
//! `400 Failed to open PDF`. Recommended whenever only PDFs are expected:
//! every other format is more parser for a hostile file to aim at.

const std = @import("std");
const mupdf = @import("mupdf");

// malloc-backed: thread-safe and fast for many concurrent workers
// (the leak-checking allocator under `zig build test`)
const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;

const c_lib = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/tcp.h");
    @cInclude("netinet/in.h");
});

const posix = std.posix;

const Config = struct {
    port: u16 = 8080,
    /// Worker threads; 0 = one per CPU.
    workers: usize = 0,
    /// Complete requests waiting for a free worker before new ones get 503.
    queue_capacity: usize = 1024,
    /// Connections being read concurrently before new ones get 503.
    max_connections: usize = 1024,
    /// The request head must arrive within this long after accept, and the
    /// body must make progress at least this often. Also SO_RCVTIMEO.
    read_timeout_ms: u32 = 10_000,
    /// SO_SNDTIMEO for writing responses.
    write_timeout_ms: u32 = 10_000,
    /// Max size of request line + headers (431 beyond this).
    max_header_bytes: usize = 16 * 1024,
    /// Max Content-Length (413 beyond this).
    max_body_bytes: usize = 50 * 1024 * 1024,
    /// Clone worker contexts from one lock-enabled base (shared store) instead
    /// of giving each worker an independent context.
    shared_store: bool = false,
    /// Total MuPDF resource store budget, split evenly across independent workers.
    store_mb: usize = 256,
    /// Threads one /text-all request may use, including its worker; 0 = one
    /// per CPU. The threads beyond the worker are shared by all requests.
    batch_threads: usize = 0,
    /// Per-worker parsed-document cache budget in MiB (0 disables the cache).
    doc_cache_mb: usize = 64,
    /// Max documents each worker keeps open.
    doc_cache_entries: usize = 8,
    /// Processing deadline per request, from the moment a worker picks it
    /// up; 0 disables it. See the module documentation.
    process_timeout_ms: u32 = 30_000,
    /// Exit (status 70) when a worker is still busy this long after its
    /// processing deadline fired; 0 = never. Inactive without a deadline.
    stuck_exit_ms: u32 = 60_000,
    /// Open uploads as PDF only, never as whatever the content looks like.
    pdf_only: bool = false,
};

/// Answer to a request that ran into `--process-timeout-ms`.
const deadline_status = "422 Unprocessable Entity";
const deadline_message = "Processing deadline exceeded";
/// Exit status of `--stuck-exit-ms` (EX_SOFTWARE).
const stuck_exit_status = 70;

// ============================================
// HTTP Parsing (minimal, fast)
// ============================================

const Request = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8,
    content_type: []const u8,
};

const FormData = struct {
    file_data: ?[]const u8 = null,
    page: i32 = 0,
    query: ?[]const u8 = null,
    scale: f32 = 1.0,
    format: RenderFormat = .png,
    quality: u8 = 85,
    /// /text-all page range: first page and one past the last (0-based).
    start: ?i32 = null,
    end: ?i32 = null,
    /// A `start` or `end` field was present but not an integer.
    bad_range: bool = false,
};

/// Output encoding for /render.
const RenderFormat = enum {
    /// PNG with the fast encoder (default): ~3x cheaper to encode than MuPDF's.
    png,
    /// PNG with MuPDF's own encoder: slower, ~15% smaller on text pages.
    @"png-small",
    jpeg,

    fn parse(s: []const u8) RenderFormat {
        if (std.ascii.eqlIgnoreCase(s, "jpeg") or std.ascii.eqlIgnoreCase(s, "jpg")) return .jpeg;
        if (std.ascii.eqlIgnoreCase(s, "png-small")) return .@"png-small";
        return .png;
    }
};

fn parseRequest(buf: []const u8) ?Request {
    const header_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    const header = buf[0..header_end];
    const body = buf[header_end + 4 ..];

    const line_end = std.mem.indexOf(u8, header, "\r\n") orelse return null;
    const request_line = header[0..line_end];

    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse return null;
    const path = parts.next() orelse return null;

    var content_type: []const u8 = "";
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "content-type:")) {
            content_type = std.mem.trim(u8, line["content-type:".len..], " ");
            break;
        }
    }

    return .{ .method = method, .path = path, .body = body, .content_type = content_type };
}

fn parseMultipart(content_type: []const u8, body: []const u8) FormData {
    var result = FormData{};

    const boundary_prefix = "boundary=";
    const boundary_start = std.mem.indexOf(u8, content_type, boundary_prefix) orelse return result;
    var bv = content_type[boundary_start + boundary_prefix.len ..];
    if (bv.len > 0 and bv[0] == '"') {
        bv = bv[1..];
        if (std.mem.indexOf(u8, bv, "\"")) |end| bv = bv[0..end];
    }

    var delim_buf: [256]u8 = undefined;
    const delim = std.fmt.bufPrint(&delim_buf, "--{s}", .{bv}) catch return result;

    var parts_iter = std.mem.splitSequence(u8, body, delim);
    while (parts_iter.next()) |part| {
        if (part.len < 4) continue;
        const trimmed = if (std.mem.startsWith(u8, part, "\r\n")) part[2..] else part;
        const sep = std.mem.indexOf(u8, trimmed, "\r\n\r\n") orelse continue;
        const ph = trimmed[0..sep];
        const pb = trimmed[sep + 4 ..];
        const cb = if (pb.len >= 2 and std.mem.endsWith(u8, pb, "\r\n")) pb[0 .. pb.len - 2] else pb;

        if (std.mem.indexOf(u8, ph, "name=\"file\"") != null) {
            result.file_data = cb;
        } else if (std.mem.indexOf(u8, ph, "name=\"page\"") != null) {
            result.page = std.fmt.parseInt(i32, std.mem.trim(u8, cb, " \r\n"), 10) catch 0;
        } else if (std.mem.indexOf(u8, ph, "name=\"query\"") != null) {
            result.query = cb;
        } else if (std.mem.indexOf(u8, ph, "name=\"scale\"") != null) {
            result.scale = std.fmt.parseFloat(f32, std.mem.trim(u8, cb, " \r\n")) catch 1.0;
        } else if (std.mem.indexOf(u8, ph, "name=\"format\"") != null) {
            result.format = RenderFormat.parse(std.mem.trim(u8, cb, " \r\n"));
        } else if (std.mem.indexOf(u8, ph, "name=\"quality\"") != null) {
            const q = std.fmt.parseInt(u8, std.mem.trim(u8, cb, " \r\n"), 10) catch 85;
            result.quality = std.math.clamp(q, 1, 100);
        } else if (std.mem.indexOf(u8, ph, "name=\"start\"") != null) {
            result.start = std.fmt.parseInt(i32, std.mem.trim(u8, cb, " \r\n"), 10) catch blk: {
                result.bad_range = true;
                break :blk null;
            };
        } else if (std.mem.indexOf(u8, ph, "name=\"end\"") != null) {
            result.end = std.fmt.parseInt(i32, std.mem.trim(u8, cb, " \r\n"), 10) catch blk: {
                result.bad_range = true;
                break :blk null;
            };
        }
    }
    return result;
}

// ============================================
// Response helpers
// ============================================

/// Where a worker writes its response, and whether the connection may be
/// reused for another request afterwards.
const Out = struct {
    stream: std.net.Stream,
    keep_alive: bool = false,
    /// Cleared when a write fails; the connection is then closed.
    ok: bool = true,
};

/// Write all of `header` then `body` with writev(), so the body is never
/// copied into a combined buffer. Loops over partial writes (large PNGs,
/// SO_SNDTIMEO).
fn writeAll2(fd: posix.socket_t, header: []const u8, body: []const u8) !void {
    var iov = [2]posix.iovec_const{
        .{ .base = header.ptr, .len = header.len },
        .{ .base = body.ptr, .len = body.len },
    };
    var vecs: []posix.iovec_const = iov[0..if (body.len > 0) 2 else 1];
    while (vecs.len > 0) {
        var n = try posix.writev(fd, vecs);
        while (vecs.len > 0 and n >= vecs[0].len) {
            n -= vecs[0].len;
            vecs = vecs[1..];
        }
        if (vecs.len > 0) {
            vecs[0].base += n;
            vecs[0].len -= n;
        }
    }
}

fn sendFull(out: *Out, status: []const u8, ctype: []const u8, body: []const u8) void {
    if (!out.ok) return;
    var hb: [256]u8 = undefined;
    const h = std.fmt.bufPrint(&hb, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: {s}\r\nAccess-Control-Allow-Origin: *\r\n\r\n", .{
        status, ctype, body.len, if (out.keep_alive) "keep-alive" else "close",
    }) catch {
        out.ok = false;
        return;
    };
    writeAll2(out.stream.handle, h, body) catch {
        out.ok = false;
    };
}

fn sendJson(out: *Out, body: []const u8) void {
    sendFull(out, "200 OK", "application/json", body);
}

fn sendError(out: *Out, status: []const u8, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}", .{msg}) catch return;
    sendFull(out, status, "application/json", body);
}

/// Error response for a failed MuPDF call: the deadline answer if that is why
/// it failed, otherwise `status` and `msg`.
fn sendOpError(out: *Out, err: mupdf.Error, status: []const u8, msg: []const u8) void {
    switch (err) {
        error.Timeout, error.Aborted => sendError(out, deadline_status, deadline_message),
        else => sendError(out, status, msg),
    }
}

/// Error response on a connection that is closed right after.
fn sendErrorClose(stream: std.net.Stream, status: []const u8, msg: []const u8) void {
    var out = Out{ .stream = stream };
    sendError(&out, status, msg);
}

// ============================================
// JSON helpers
// ============================================

fn jsonEscape(input: []const u8, buf: []u8) []const u8 {
    var i: usize = 0;
    for (input) |ch| {
        if (i + 6 >= buf.len) break;
        switch (ch) {
            '"' => { buf[i] = '\\'; buf[i + 1] = '"'; i += 2; },
            '\\' => { buf[i] = '\\'; buf[i + 1] = '\\'; i += 2; },
            '\n' => { buf[i] = '\\'; buf[i + 1] = 'n'; i += 2; },
            '\r' => { buf[i] = '\\'; buf[i + 1] = 'r'; i += 2; },
            '\t' => { buf[i] = '\\'; buf[i + 1] = 't'; i += 2; },
            else => if (ch >= 0x20) { buf[i] = ch; i += 1; },
        }
    }
    return buf[0..i];
}

// ============================================
// Per-worker document cache
// ============================================
//
// Opening example.pdf costs ~2.5 ms of xref repair, and dropping a document
// also empties its fonts and images from the resource store, so every request
// paid to re-parse them. Each worker keeps its last few documents open,
// keyed by the request bytes.
//
// - A cache belongs to one worker and only ever touches that worker's
//   fz_context, so a document never crosses threads. A request for the same
//   bytes that lands on the other worker is just a miss there.
// - A hit requires equal length, equal seeded 64-bit hash, *and* equal bytes
//   (memcmp against a private copy). A hash collision, accidental or crafted,
//   can therefore never serve another upload's document.
// - A document is admitted on the second request for its bytes (within the
//   last 64 distinct uncached ones). The first is served like before, opened
//   and dropped, so unique uploads cost only the hash and cannot push out
//   documents that are being reused.
// - The entry owns a private copy of the bytes and the document is opened
//   from that copy (openFromMemory borrows, it does not copy), so the
//   document never points into a request buffer. Cost per entry is estimated
//   as 2x the file size (the copy plus parsed objects and caches). Entries
//   are evicted least-recently-used once the byte budget or the entry cap
//   would be exceeded. Documents larger than the whole
//   budget are opened per request and never cached.
// - A document whose request failed is evicted, so error paths always see a
//   freshly opened document on the next attempt.
// - /text and /text-all also keep each page's extracted text with its
//   document (the text is a pure function of the bytes and the page index,
//   and mupdf.batch's text is byte-identical to Page.getText). Its size
//   counts toward the same budget and it is freed with the document.

const DocCache = struct {
    ctx: *mupdf.Context,
    max_bytes: usize,
    max_entries: usize,
    seed: u64,
    used_bytes: usize = 0,
    clock: u64 = 0,
    /// Heap-allocated so a borrowed `*mupdf.Document` (which pages point to)
    /// stays put while other entries are evicted.
    entries: std.ArrayListUnmanaged(*Entry) = .{},
    hits: u64 = 0,
    misses: u64 = 0,
    /// Hashes of recent uncached opens. A document is only cached the second
    /// time its hash is seen, so one-off uploads skip the copy and never evict
    /// documents that are actually being reused.
    seen: [seen_capacity]u64 = undefined,
    seen_len: usize = 0,
    seen_next: usize = 0,
    /// `--pdf-only`: open with MuPDF's PDF parser only (see `openDoc`).
    pdf_only: bool = false,

    const seen_capacity = 64;

    const Entry = struct {
        hash: u64,
        bytes: []u8,
        doc: mupdf.Document,
        cost: usize,
        last_used: u64,
        texts: std.ArrayListUnmanaged(PageText) = .{},
    };

    const PageText = struct { page: i32, text: []u8 };

    /// A document borrowed for one request. Release it with `DocCache.release`.
    const Ref = struct {
        doc: *mupdf.Document,
        /// Not in the cache: the request owns it and release() drops it.
        temp: ?mupdf.Document = null,
        /// Set by the handler once the request succeeded; otherwise release()
        /// evicts the cached document.
        ok: bool = false,
    };

    fn init(ctx: *mupdf.Context, max_bytes: usize, max_entries: usize) DocCache {
        var seed: u64 = undefined;
        std.crypto.random.bytes(std.mem.asBytes(&seed));
        return .{ .ctx = ctx, .max_bytes = max_bytes, .max_entries = max_entries, .seed = seed };
    }

    /// Every open of an upload goes through here. Uploads are declared as
    /// PDF; unless `pdf_only` is set MuPDF still opens them as whatever
    /// their content is.
    fn openDoc(self: *DocCache, data: []const u8) mupdf.Error!mupdf.Document {
        return mupdf.Document.openFromMemoryWith(self.ctx, data, .{ .magic = "application/pdf", .strict_format = self.pdf_only });
    }

    fn deinit(self: *DocCache) void {
        while (self.entries.items.len > 0) self.evict(self.entries.items.len - 1);
        self.entries.deinit(allocator);
    }

    fn costOf(len: usize) usize {
        return len *| 2;
    }

    fn enabled(self: *const DocCache) bool {
        return self.max_bytes > 0 and self.max_entries > 0;
    }

    fn find(self: *DocCache, hash: u64, data: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (e.hash == hash and e.bytes.len == data.len and std.mem.eql(u8, e.bytes, data)) return i;
        }
        return null;
    }

    /// True if `hash` was recorded by an earlier call; otherwise records it.
    /// A false positive only means a document gets cached one request early.
    fn seenBefore(self: *DocCache, hash: u64) bool {
        for (self.seen[0..self.seen_len]) |h| {
            if (h == hash) return true;
        }
        self.seen[self.seen_next] = hash;
        self.seen_next = (self.seen_next + 1) % seen_capacity;
        self.seen_len = @min(self.seen_len + 1, seen_capacity);
        return false;
    }

    fn evict(self: *DocCache, i: usize) void {
        const e = self.entries.swapRemove(i);
        e.doc.deinit();
        allocator.free(e.bytes);
        for (e.texts.items) |t| allocator.free(t.text);
        e.texts.deinit(allocator);
        self.used_bytes -= e.cost;
        allocator.destroy(e);
    }

    fn entryOf(self: *DocCache, ref: *const Ref) ?*Entry {
        if (ref.temp != null) return null;
        for (self.entries.items) |e| {
            if (&e.doc == ref.doc) return e;
        }
        return null;
    }

    /// Previously extracted text of `page` for the document behind `ref`.
    fn cachedText(self: *DocCache, ref: *const Ref, page: i32) ?[]const u8 {
        const e = self.entryOf(ref) orelse return null;
        for (e.texts.items) |t| {
            if (t.page == page) return t.text;
        }
        return null;
    }

    /// Remember `text` (copied) as the text of `page`, if it fits the budget
    /// without evicting the document it belongs to. Best effort.
    fn storeText(self: *DocCache, ref: *const Ref, page: i32, text: []const u8) void {
        const cost = text.len + @sizeOf(PageText);
        if (self.entryOf(ref) == null) return;
        // Make room by evicting other documents (the current one is the most
        // recently used, so evictLru never picks it while others exist).
        while (self.used_bytes + cost > self.max_bytes and self.entries.items.len > 1) self.evictLru();
        if (self.used_bytes + cost > self.max_bytes) return;
        // Evicting may have moved the entry: look it up again.
        const e = self.entryOf(ref) orelse return;
        const copy = allocator.dupe(u8, text) catch return;
        e.texts.append(allocator, .{ .page = page, .text = copy }) catch {
            allocator.free(copy);
            return;
        };
        e.cost += cost;
        self.used_bytes += cost;
    }

    fn evictLru(self: *DocCache) void {
        var oldest: usize = 0;
        for (self.entries.items, 0..) |e, i| {
            if (e.last_used < self.entries.items[oldest].last_used) oldest = i;
        }
        self.evict(oldest);
    }

    /// Return the parsed document for `data`, opening it on a miss.
    /// The returned Ref is valid until `release`, which must be called
    /// before the next `open` on this cache.
    fn open(self: *DocCache, data: []const u8, out_ref: *Ref) mupdf.Error!void {
        if (try self.openCached(data, out_ref)) return;
        out_ref.* = .{ .doc = undefined, .temp = try self.openDoc(data) };
        out_ref.doc = &out_ref.temp.?;
    }

    /// The cached document for `data`, admitting it if this is its second
    /// sighting. Returns false, with `out_ref` untouched, when the document
    /// is not (and will not now be) cached: the cache is off, the file is too
    /// big, it is the first sighting, or the cache's copy could not be
    /// allocated. Only on true must `release` be called.
    fn openCached(self: *DocCache, data: []const u8, out_ref: *Ref) mupdf.Error!bool {
        self.clock += 1;
        const cost = costOf(data.len);
        if (!self.enabled() or cost > self.max_bytes) return false;

        const hash = std.hash.XxHash3.hash(self.seed, data);
        if (self.find(hash, data)) |i| {
            self.hits += 1;
            const e = self.entries.items[i];
            e.last_used = self.clock;
            out_ref.* = .{ .doc = &e.doc };
            return true;
        }
        self.misses += 1;

        if (!self.seenBefore(hash)) return false;
        // Out of memory for the cache's copy: serve this request uncached.
        const e = (try self.newEntry(hash, data, cost)) orelse return false;
        out_ref.* = .{ .doc = &e.doc };
        return true;
    }

    /// Copy `data`, open the document from that copy and insert it, evicting
    /// LRU entries to make room. `openFromMemory` borrows its buffer, so the
    /// entry's private copy is what keeps the document's bytes alive; the
    /// request buffer is freed once the response is sent. Returns null on OOM.
    fn newEntry(self: *DocCache, hash: u64, data: []const u8, cost: usize) mupdf.Error!?*Entry {
        const e = allocator.create(Entry) catch return null;
        const bytes = allocator.dupe(u8, data) catch {
            allocator.destroy(e);
            return null;
        };
        var doc = self.openDoc(bytes) catch |err| {
            allocator.free(bytes);
            allocator.destroy(e);
            return err;
        };
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= self.max_entries or self.used_bytes + cost > self.max_bytes))
        {
            self.evictLru();
        }
        self.entries.append(allocator, e) catch {
            doc.deinit();
            allocator.free(bytes);
            allocator.destroy(e);
            return null;
        };
        e.* = .{ .hash = hash, .bytes = bytes, .doc = doc, .cost = cost, .last_used = self.clock };
        self.used_bytes += cost;
        return e;
    }

    fn release(self: *DocCache, ref: *Ref) void {
        if (ref.temp) |*t| {
            t.deinit();
            return;
        }
        if (ref.ok) return;
        for (self.entries.items, 0..) |e, i| {
            if (&e.doc == ref.doc) {
                self.evict(i);
                return;
            }
        }
    }
};

// ============================================
// Route Handlers
// ============================================

fn handleHealth(out: *Out) void {
    sendJson(out, "{\"status\":\"ok\",\"service\":\"zig-mupdf\"}");
}

fn handleInfo(cache: *DocCache, out: *Out, form: FormData) void {
    const file_data = form.file_data orelse {
        sendError(out, "400 Bad Request", "No file uploaded");
        return;
    };

    var ref: DocCache.Ref = undefined;
    cache.open(file_data, &ref) catch {
        sendError(out, "400 Bad Request", "Failed to open PDF");
        return;
    };
    defer cache.release(&ref);
    const doc = ref.doc;

    const page_count = doc.pageCount() catch {
        sendError(out, "422 Unprocessable Entity", "Malformed page tree");
        return;
    };
    const needs_password = doc.needsPassword() catch true;

    var metadata = doc.getAllMetadata(allocator) catch {
        sendError(out, "500 Internal Server Error", "Metadata read failed");
        return;
    };
    defer metadata.deinit();

    var esc_bufs: [6][2048]u8 = undefined;
    const title = if (metadata.title) |t| jsonEscape(t, &esc_bufs[0]) else "";
    const author_val = if (metadata.author) |a| jsonEscape(a, &esc_bufs[1]) else "";
    const subject = if (metadata.subject) |s| jsonEscape(s, &esc_bufs[2]) else "";
    const creator_val = if (metadata.creator) |cv| jsonEscape(cv, &esc_bufs[3]) else "";
    const producer = if (metadata.producer) |p| jsonEscape(p, &esc_bufs[4]) else "";
    const format = if (metadata.format) |f| jsonEscape(f, &esc_bufs[5]) else "";

    // Pages array
    var pages_buf: [16384]u8 = undefined;
    var pl: usize = 1;
    pages_buf[0] = '[';

    const show: i32 = @min(page_count, 50);
    var i: i32 = 0;
    while (i < show) : (i += 1) {
        var page = doc.loadPage(i) catch |err| switch (err) {
            // Past the deadline: do not answer with half the pages.
            error.Timeout, error.Aborted => return sendOpError(out, err, "", ""),
            else => continue,
        };
        defer page.deinit();
        const b = page.bounds() catch continue;
        if (pl > 1) { pages_buf[pl] = ','; pl += 1; }
        const e = std.fmt.bufPrint(pages_buf[pl..], "{{\"page\":{d},\"width\":{d:.1},\"height\":{d:.1},\"rotation\":{d}}}", .{ i, b.width(), b.height(), page.rotation() }) catch break;
        pl += e.len;
    }
    pages_buf[pl] = ']';
    pl += 1;

    var resp_buf: [32768]u8 = undefined;
    const body = std.fmt.bufPrint(&resp_buf, "{{\"page_count\":{d},\"is_pdf\":{},\"needs_password\":{},\"format\":\"{s}\",\"title\":\"{s}\",\"author\":\"{s}\",\"subject\":\"{s}\",\"creator\":\"{s}\",\"producer\":\"{s}\",\"pages\":{s}}}", .{
        page_count, doc.isPdf(), needs_password, format, title, author_val, subject, creator_val, producer, pages_buf[0..pl],
    }) catch { sendError(out, "500 Internal Server Error", "Response too large"); return; };

    ref.ok = true;
    sendJson(out, body);
}

fn handleText(cache: *DocCache, out: *Out, form: FormData) void {
    const file_data = form.file_data orelse { sendError(out, "400 Bad Request", "No file"); return; };

    var ref: DocCache.Ref = undefined;
    cache.open(file_data, &ref) catch {
        sendError(out, "400 Bad Request", "Failed to open PDF");
        return;
    };
    defer cache.release(&ref);
    const doc = ref.doc;

    const page_count = doc.pageCount() catch { sendError(out, "422 Unprocessable Entity", "Malformed page tree"); return; };
    if (form.page < 0 or form.page >= page_count) {
        ref.ok = true; // client error, document is fine
        sendError(out, "400 Bad Request", "Page out of range"); return;
    }

    var owned_text: ?[]u8 = null;
    defer if (owned_text) |t| allocator.free(t);
    const text: []const u8 = cache.cachedText(&ref, form.page) orelse blk: {
        var page = doc.loadPage(form.page) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Load page failed"); return; };
        defer page.deinit();
        const t = page.getText(allocator) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Text extraction failed"); return; };
        owned_text = t;
        cache.storeText(&ref, form.page, t);
        break :blk t;
    };

    const esc_buf = allocator.alloc(u8, text.len * 2 + 1) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    defer allocator.free(esc_buf);
    const escaped = jsonEscape(text, esc_buf);

    const prefix = std.fmt.allocPrint(allocator, "{{\"page\":{d},\"text\":\"", .{form.page}) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    defer allocator.free(prefix);
    const suffix = "\"}";

    const body = allocator.alloc(u8, prefix.len + escaped.len + suffix.len) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    defer allocator.free(body);
    @memcpy(body[0..prefix.len], prefix);
    @memcpy(body[prefix.len .. prefix.len + escaped.len], escaped);
    @memcpy(body[prefix.len + escaped.len ..], suffix);

    ref.ok = true;
    sendJson(out, body);
}

/// Threads beyond the request's own worker that /text-all requests may use,
/// server-wide. Set once in main() before the workers start.
var batch_spare_threads = std.atomic.Value(usize).init(0);

/// Take every spare batch thread currently available (possibly none).
fn acquireBatchThreads() usize {
    var avail = batch_spare_threads.load(.monotonic);
    while (avail > 0) {
        avail = batch_spare_threads.cmpxchgWeak(avail, 0, .monotonic, .monotonic) orelse return avail;
    }
    return 0;
}

fn releaseBatchThreads(n: usize) void {
    _ = batch_spare_threads.fetchAdd(n, .monotonic);
}

/// One page of a /text-all response: text from the batch or from the cache.
const TextAllPage = struct {
    page: i32,
    text: ?[]const u8 = null,
    err: ?mupdf.Error = null,
};

/// Extract text from every page (or [start, end)) in parallel. A page that
/// fails is reported in place with an "error" member; the rest still come back.
///
/// The document goes through this worker's cache like every other endpoint
/// (cached on its second sighting). Once it is cached, pages whose text the
/// worker already holds (from /text or an earlier /text-all) are served from
/// the cache, the batch only runs over the span of pages still missing, and
/// the text it extracts is cached for next time. `threads` is 0 when every
/// page came from the cache.
///
/// The batch never touches the cache: its threads open the request's own
/// bytes on their own independent contexts, so the cached `fz_document` stays
/// on this worker's context, and the cache is only read and written by this
/// thread, before and after the batch (which joins all its threads before
/// returning). The cached document is the most recently used entry, so
/// storing text can never evict it while it is borrowed.
fn handleTextAll(cache: *DocCache, out: *Out, form: FormData) void {
    const file_data = form.file_data orelse { sendError(out, "400 Bad Request", "No file"); return; };
    if (form.bad_range) { sendError(out, "400 Bad Request", "start and end must be integers"); return; }
    const start = form.start orelse 0;

    var ref: DocCache.Ref = undefined;
    const cached = cache.openCached(file_data, &ref) catch {
        sendError(out, "400 Bad Request", "Failed to open PDF");
        return;
    };
    defer if (cached) cache.release(&ref);

    // [span_start, span_end): the pages the batch still has to extract.
    var span_start: i32 = start;
    var span_end: ?i32 = form.end;
    var need_batch = true;
    var page_count: i32 = 0;
    var end: i32 = 0;
    if (cached) {
        const doc = ref.doc;
        if (doc.needsPassword() catch false) {
            ref.ok = true;
            sendError(out, "422 Unprocessable Entity", "Document requires a password");
            return;
        }
        page_count = doc.pageCount() catch { sendError(out, "422 Unprocessable Entity", "Malformed page tree"); return; };
        // Same range rules as mupdf.batch.
        if (start < 0 or start > page_count or (start == page_count and page_count > 0)) {
            ref.ok = true;
            sendError(out, "400 Bad Request", "Invalid page range");
            return;
        }
        end = @min(form.end orelse page_count, page_count);
        if (end < start) {
            ref.ok = true;
            sendError(out, "400 Bad Request", "Invalid page range");
            return;
        }
        var first_missing: ?i32 = null;
        var last_missing: i32 = 0;
        var p = start;
        while (p < end) : (p += 1) {
            if (cache.cachedText(&ref, p) == null) {
                if (first_missing == null) first_missing = p;
                last_missing = p;
            }
        }
        if (first_missing) |f| {
            span_start = f;
            span_end = last_missing + 1;
        } else need_batch = false;
    }

    var batch: ?mupdf.batch.BatchResult = null;
    defer if (batch) |*r| r.deinit();
    if (need_batch) {
        const spare = acquireBatchThreads();
        defer releaseBatchThreads(spare);
        batch = mupdf.batch.textAll(allocator, file_data, "application/pdf", .{
            .start = span_start,
            .end = span_end,
            .max_threads = 1 + spare,
            .quiet = true,
            .strict_format = cache.pdf_only,
            // The batch runs on its own contexts; this covers all of them.
            .cancel = cache.ctx.cancelToken(),
        }) catch |err| {
            switch (err) {
                error.Timeout, error.Aborted => sendOpError(out, err, "", ""),
                error.OpenFailed => sendError(out, "400 Bad Request", "Failed to open PDF"),
                error.InvalidArgument, error.PageOutOfRange => sendError(out, "400 Bad Request", "Invalid page range"),
                error.NeedsPassword, error.InvalidPassword => sendError(out, "422 Unprocessable Entity", "Document requires a password"),
                error.MupdfError => sendError(out, "422 Unprocessable Entity", "Malformed page tree"),
                else => sendError(out, "500 Internal Server Error", "Text extraction failed"),
            }
            return;
        };
        if (!cached) {
            page_count = batch.?.page_count;
            end = start + @as(i32, @intCast(batch.?.pages.len));
        }
    }

    const pages = allocator.alloc(TextAllPage, @intCast(end - start)) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    defer allocator.free(pages);
    for (pages, 0..) |*tp, i| {
        const p = start + @as(i32, @intCast(i));
        tp.* = .{ .page = p };
        if (batch) |r| {
            if (r.get(p)) |o| {
                tp.text = o.data;
                tp.err = o.err;
                if (cached and o.data != null and cache.cachedText(&ref, p) == null) cache.storeText(&ref, p, o.data.?);
                continue;
            }
        }
        // Outside the batch span: the page was cached when the span was chosen.
        tp.text = if (cached) cache.cachedText(&ref, p) else null;
        if (tp.text == null) tp.err = error.MupdfError;
    }

    var max_text: usize = 0;
    for (pages) |tp| {
        if (tp.text) |text| max_text = @max(max_text, text.len);
    }
    // jsonEscape at most doubles the input and stops 6 bytes short of the end.
    const esc_buf = allocator.alloc(u8, max_text * 2 + 8) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    defer allocator.free(esc_buf);

    var body = std.ArrayListUnmanaged(u8){};
    defer body.deinit(allocator);
    const threads = if (batch) |r| r.threads_used else 0;
    writeTextAllJson(&body, pages, page_count, start, threads, esc_buf) catch { sendError(out, "500 Internal Server Error", "OOM"); return; };
    if (cached) ref.ok = true;
    sendJson(out, body.items);
}

fn writeTextAllJson(body: *std.ArrayListUnmanaged(u8), pages: []const TextAllPage, page_count: i32, start: i32, threads: usize, esc_buf: []u8) !void {
    var failed: usize = 0;
    for (pages) |tp| {
        if (tp.text == null) failed += 1;
    }
    const n_pages: i32 = @intCast(pages.len);
    try body.print(allocator, "{{\"page_count\":{d},\"start\":{d},\"end\":{d},\"threads\":{d},\"failed\":{d},\"pages\":[", .{
        page_count, start, start + n_pages, threads, failed,
    });
    for (pages, 0..) |tp, i| {
        if (i > 0) try body.append(allocator, ',');
        if (tp.text) |text| {
            try body.print(allocator, "{{\"page\":{d},\"text\":\"", .{tp.page});
            try body.appendSlice(allocator, jsonEscape(text, esc_buf));
            try body.appendSlice(allocator, "\"}");
        } else {
            try body.print(allocator, "{{\"page\":{d},\"error\":\"{s}\"}}", .{ tp.page, mupdf.formatError(tp.err orelse error.MupdfError) });
        }
    }
    try body.appendSlice(allocator, "]}");
}

fn handleSearch(cache: *DocCache, out: *Out, form: FormData) void {
    const file_data = form.file_data orelse { sendError(out, "400 Bad Request", "No file"); return; };
    const query = form.query orelse { sendError(out, "400 Bad Request", "No query"); return; };

    var ref: DocCache.Ref = undefined;
    cache.open(file_data, &ref) catch {
        sendError(out, "400 Bad Request", "Failed to open PDF");
        return;
    };
    defer cache.release(&ref);
    const doc = ref.doc;

    const page_count = doc.pageCount() catch { sendError(out, "422 Unprocessable Entity", "Malformed page tree"); return; };
    if (form.page < 0 or form.page >= page_count) {
        ref.ok = true; // client error, document is fine
        sendError(out, "400 Bad Request", "Page out of range"); return;
    }

    var page = doc.loadPage(form.page) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Load failed"); return; };
    defer page.deinit();

    const hits = page.search(query, allocator) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Search failed"); return; };
    defer allocator.free(hits);

    var buf: [32768]u8 = undefined;
    var len: usize = 0;
    var qesc: [1024]u8 = undefined;
    const qe = jsonEscape(query, &qesc);
    const hdr = std.fmt.bufPrint(buf[0..], "{{\"page\":{d},\"query\":\"{s}\",\"hit_count\":{d},\"hits\":[", .{ form.page, qe, hits.len }) catch { sendError(out, "500 Internal Server Error", "Response too large"); return; };
    len = hdr.len;

    for (hits, 0..) |hit, idx| {
        if (idx > 0) { buf[len] = ','; len += 1; }
        const r = hit.quad.toRect();
        const e = std.fmt.bufPrint(buf[len..], "{{\"x\":{d:.1},\"y\":{d:.1},\"width\":{d:.1},\"height\":{d:.1}}}", .{ r.x0, r.y0, r.width(), r.height() }) catch break;
        len += e.len;
    }
    @memcpy(buf[len .. len + 2], "]}");
    len += 2;

    ref.ok = true;
    sendJson(out, buf[0..len]);
}

fn handleRender(cache: *DocCache, out: *Out, form: FormData) void {
    const file_data = form.file_data orelse { sendError(out, "400 Bad Request", "No file"); return; };

    var timer = std.time.Timer.start() catch unreachable;

    var ref: DocCache.Ref = undefined;
    cache.open(file_data, &ref) catch {
        sendError(out, "400 Bad Request", "Failed to open PDF");
        return;
    };
    defer cache.release(&ref);
    const doc = ref.doc;
    const t_open = timer.lap();

    const page_count = doc.pageCount() catch { sendError(out, "422 Unprocessable Entity", "Malformed page tree"); return; };
    if (form.page < 0 or form.page >= page_count) {
        ref.ok = true; // client error, document is fine
        sendError(out, "400 Bad Request", "Page out of range"); return;
    }

    var page = doc.loadPage(form.page) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Load failed"); return; };
    defer page.deinit();
    const t_load = timer.lap();

    const scale = if (form.scale > 0 and form.scale <= 10) form.scale else 1.0;

    var pixmap = page.toPixmap(scale, 0.0) catch |err| { sendOpError(out, err, "500 Internal Server Error", "Render failed"); return; };
    defer pixmap.deinit();
    const t_render = timer.lap();

    const encoded = switch (form.format) {
        .png => pixmap.toPngWith(allocator, .{ .compression = .fast }),
        .@"png-small" => pixmap.toPngWith(allocator, .{ .compression = .default }),
        .jpeg => pixmap.toJpeg(allocator, form.quality),
    } catch { sendError(out, "500 Internal Server Error", "Image encode failed"); return; };
    defer allocator.free(encoded);
    const t_png = timer.lap();

    ref.ok = true;
    sendFull(out, "200 OK", if (form.format == .jpeg) "image/jpeg" else "image/png", encoded);
    const t_send = timer.lap();

    std.debug.print("  render: open={d:.1}ms load={d:.1}ms render={d:.1}ms encode={d:.1}ms send={d:.1}ms total={d:.1}ms\n", .{
        @as(f64, @floatFromInt(t_open)) / 1_000_000.0,
        @as(f64, @floatFromInt(t_load)) / 1_000_000.0,
        @as(f64, @floatFromInt(t_render)) / 1_000_000.0,
        @as(f64, @floatFromInt(t_png)) / 1_000_000.0,
        @as(f64, @floatFromInt(t_send)) / 1_000_000.0,
        @as(f64, @floatFromInt(t_open + t_load + t_render + t_png + t_send)) / 1_000_000.0,
    });
}

// ============================================
// Request routing (worker threads)
// ============================================

/// Serve one fully-buffered request. The caller closes or keeps the
/// connection according to `out` afterwards.
fn serveRequest(cache: *DocCache, out: *Out, raw: []const u8) void {
    const request = parseRequest(raw) orelse {
        out.keep_alive = false;
        sendError(out, "400 Bad Request", "Malformed request");
        return;
    };

    // Route
    if (std.mem.eql(u8, request.path, "/health")) {
        handleHealth(out);
    } else if (std.mem.eql(u8, request.method, "POST")) {
        // Zero-copy: the form fields are slices into the request buffer.
        const form = if (std.mem.indexOf(u8, request.content_type, "multipart/form-data") != null)
            parseMultipart(request.content_type, request.body)
        else
            FormData{ .file_data = if (request.body.len > 0) request.body else null };

        if (std.mem.eql(u8, request.path, "/info")) handleInfo(cache, out, form)
        else if (std.mem.eql(u8, request.path, "/text")) handleText(cache, out, form)
        else if (std.mem.eql(u8, request.path, "/text-all")) handleTextAll(cache, out, form)
        else if (std.mem.eql(u8, request.path, "/search")) handleSearch(cache, out, form)
        else if (std.mem.eql(u8, request.path, "/render")) handleRender(cache, out, form)
        else sendError(out, "404 Not Found", "Unknown endpoint");
    } else if (std.mem.eql(u8, request.method, "GET") and std.mem.eql(u8, request.path, "/")) {
        sendFull(out, "200 OK", "text/plain",
            \\zig-mupdf PDF Server
            \\
            \\Endpoints:
            \\  GET  /health              Health check
            \\  POST /info                PDF metadata (form: file=@doc.pdf)
            \\  POST /text                Extract text (form: file, page=0)
            \\  POST /text-all            Extract text from all pages in parallel (form: file, start=0, end=N)
            \\  POST /search              Search text  (form: file, page=0, query=term)
            \\  POST /render              Render page  (form: file, page=0, scale=2.0,
            \\                                         format=png|png-small|jpeg, quality=85)
        );
    } else {
        sendError(out, "404 Not Found", "Unknown endpoint");
    }
}

// ============================================
// Worker pool
// ============================================

/// A complete request handed from the reader loop to a worker.
const Job = struct {
    stream: std.net.Stream,
    /// Owned bytes: the request (head + body) followed by any pipelined bytes
    /// that arrived after it.
    data: std.ArrayListUnmanaged(u8),
    request_len: usize,
    keep_alive: bool,
};

/// Bounded FIFO of complete requests shared by the reader loop and workers.
const JobQueue = struct {
    mutex: std.Thread.Mutex = .{},
    not_empty: std.Thread.Condition = .{},
    items: []Job,
    head: usize = 0,
    len: usize = 0,

    /// Returns false if the queue is full.
    fn push(self: *JobQueue, job: Job) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.len == self.items.len) return false;
        self.items[(self.head + self.len) % self.items.len] = job;
        self.len += 1;
        self.not_empty.signal();
        return true;
    }

    fn pop(self: *JobQueue) Job {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.len == 0) self.not_empty.wait(&self.mutex);
        const job = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.len -= 1;
        return job;
    }
};

/// A keep-alive connection a worker has answered, going back to the reader
/// loop to wait for its next request.
const Returned = struct {
    stream: std.net.Stream,
    /// Pipelined bytes already received after the previous request.
    buf: std.ArrayListUnmanaged(u8),
};

/// Workers push answered keep-alive connections here and wake the reader's
/// poll() through a pipe.
const Handback = struct {
    mutex: std.Thread.Mutex = .{},
    items: std.ArrayListUnmanaged(Returned) = .{},
    wake_r: posix.fd_t,
    wake_w: posix.fd_t,

    fn push(self: *Handback, r: Returned) bool {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.items.append(allocator, r) catch return false;
        }
        // A full pipe already guarantees a wakeup.
        _ = posix.write(self.wake_w, "x") catch {};
        return true;
    }

    /// Move every returned connection into `into` (emptied by the caller).
    fn takeAll(self: *Handback, into: *std.ArrayListUnmanaged(Returned)) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.mem.swap(std.ArrayListUnmanaged(Returned), &self.items, into);
    }
};

const Worker = struct {
    cache: DocCache,
    queue: *JobQueue,
    handback: *Handback,
    /// Attached to this worker's context; fired by `deadline.watchdog`.
    token: mupdf.CancelToken = .{},
    deadline: ?*Deadline = null,
    /// `Deadline.clock` reading when the current request started; 0 = idle.
    busy_since_ns: std.atomic.Value(u64) = .init(0),
};

/// `--process-timeout-ms`: one watchdog for every worker's token.
const Deadline = struct {
    watchdog: mupdf.Watchdog = .{},
    timeout_ns: u64,
    clock: std.time.Timer,

    /// Start the clock on a request. Returns false if the worker has no
    /// deadline.
    fn begin(w: *Worker) bool {
        const self = w.deadline orelse return false;
        w.busy_since_ns.store(@max(1, self.clock.read()), .monotonic);
        self.watchdog.arm(&w.token, self.timeout_ns);
        return true;
    }

    /// Stop the clock and make the worker's token good for the next request.
    /// Returns whether the deadline fired.
    fn end(w: *Worker) bool {
        const self = w.deadline orelse return false;
        self.watchdog.disarm(&w.token);
        const fired = w.token.isCancelled();
        w.token.reset();
        w.busy_since_ns.store(0, .monotonic);
        return fired;
    }
};

/// Serve one request under the worker's processing deadline.
fn serveWithDeadline(w: *Worker, out: *Out, raw: []const u8) void {
    _ = Deadline.begin(w);
    serveRequest(&w.cache, out, raw);
    if (Deadline.end(w)) {
        const line_end = std.mem.indexOfAny(u8, raw, "\r\n") orelse raw.len;
        std.debug.print("  deadline: {s} stopped after {d} ms\n", .{ raw[0..@min(line_end, 80)], w.deadline.?.timeout_ns / std.time.ns_per_ms });
    }
}

/// `--stuck-exit-ms`, and a log line when a worker overruns its deadline:
/// the deadline is cooperative, so a worker whose MuPDF call does not poll
/// the cookie keeps running after the token fired.
fn stuckMonitor(workers: []Worker, deadline: *Deadline, stuck_exit_ms: u32) void {
    const warn_after_ns: u64 = std.time.ns_per_s;
    const exit_after_ns = @as(u64, stuck_exit_ms) * std.time.ns_per_ms;
    const warned = allocator.alloc(u64, workers.len) catch return;
    @memset(warned, 0);
    while (true) {
        std.Thread.sleep(100 * std.time.ns_per_ms);
        const now = deadline.clock.read();
        for (workers, warned, 0..) |*w, *warned_for, i| {
            const since = w.busy_since_ns.load(.monotonic);
            if (since == 0 or now < since + deadline.timeout_ns) continue;
            const over_ns = now - since - deadline.timeout_ns;
            if (stuck_exit_ms != 0 and over_ns >= exit_after_ns) {
                std.debug.print("  worker {d} is still busy {d} ms after its processing deadline: exiting ({d}) so the supervisor restarts the server\n", .{ i, over_ns / std.time.ns_per_ms, stuck_exit_status });
                std.process.exit(stuck_exit_status);
            }
            if (over_ns >= warn_after_ns and warned_for.* != since) {
                warned_for.* = since;
                std.debug.print("  worker {d} has not returned {d} ms after its processing deadline (MuPDF is in a step that does not poll the cookie)\n", .{ i, over_ns / std.time.ns_per_ms });
            }
        }
    }
}

fn workerMain(w: *Worker) void {
    while (true) {
        var job = w.queue.pop();
        var out = Out{ .stream = job.stream, .keep_alive = job.keep_alive };
        serveWithDeadline(w, &out, job.data.items[0..job.request_len]);
        if (out.keep_alive and out.ok) {
            // Hand the connection back with a fresh, small buffer holding only
            // the pipelined bytes, so idle connections do not pin large uploads.
            var buf: std.ArrayListUnmanaged(u8) = .{};
            const keep = buf.appendSlice(allocator, job.data.items[job.request_len..]);
            job.data.deinit(allocator);
            if (keep) |_| {
                if (w.handback.push(.{ .stream = job.stream, .buf = buf })) continue;
            } else |_| {}
            buf.deinit(allocator);
            job.stream.close();
        } else {
            job.data.deinit(allocator);
            job.stream.close();
        }
    }
}

// ============================================
// Request reader (main thread)
// ============================================
//
// Workers never block on a client socket. The main thread reads every
// request with non-blocking sockets and poll(), enforcing:
//   - the request head must arrive within read_timeout_ms of accept
//     (defeats slowloris trickling headers),
//   - the body must make progress at least every read_timeout_ms (408 otherwise),
//   - head <= max_header_bytes (431), Content-Length <= max_body_bytes (413),
//   - a valid Content-Length (400) and no chunked encoding (411),
//   - EOF before Content-Length bytes arrived means 400, never a parse of a
//     truncated body.
//
// Keep-alive: HTTP/1.1 requests (unless `Connection: close`) and HTTP/1.0
// requests with `Connection: keep-alive` get their connection back from the
// worker after the response. It then waits in the poll loop like a freshly
// accepted one: the next head must arrive within read_timeout_ms (idle
// connections are closed silently) and it counts toward max_connections.

const Head = struct {
    content_length: usize = 0,
    expect_continue: bool = false,
    keep_alive: bool = false,
};

const HeadError = error{ InvalidContentLength, ChunkedUnsupported };

fn parseHead(head: []const u8) HeadError!Head {
    var result = Head{};
    var seen_length = false;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.next() orelse "";
    result.keep_alive = std.mem.endsWith(u8, request_line, " HTTP/1.1");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const len = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
            if (seen_length and len != result.content_length) return error.InvalidContentLength;
            result.content_length = len;
            seen_length = true;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            return error.ChunkedUnsupported;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            result.expect_continue = std.ascii.eqlIgnoreCase(value, "100-continue");
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var tokens = std.mem.tokenizeAny(u8, value, ", \t");
            while (tokens.next()) |tok| {
                if (std.ascii.eqlIgnoreCase(tok, "close")) {
                    result.keep_alive = false;
                    break;
                }
                if (std.ascii.eqlIgnoreCase(tok, "keep-alive")) result.keep_alive = true;
            }
        }
    }
    return result;
}

const Conn = struct {
    stream: std.net.Stream,
    buf: std.ArrayListUnmanaged(u8) = .{},
    /// Offset just past "\r\n\r\n", once the head has arrived.
    body_start: ?usize = null,
    content_length: usize = 0,
    keep_alive: bool = false,
    accepted: std.time.Instant,
    last_progress: std.time.Instant,
};

fn setSocketTimeouts(fd: posix.socket_t, cfg: Config) void {
    const rcv = posix.timeval{ .sec = @intCast(cfg.read_timeout_ms / 1000), .usec = @intCast((cfg.read_timeout_ms % 1000) * 1000) };
    const snd = posix.timeval{ .sec = @intCast(cfg.write_timeout_ms / 1000), .usec = @intCast((cfg.write_timeout_ms % 1000) * 1000) };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&rcv)) catch {};
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&snd)) catch {};
}

fn setNonblocking(fd: posix.socket_t, nonblocking: bool) !void {
    var flags: posix.O = @bitCast(@as(u32, @intCast(try posix.fcntl(fd, posix.F.GETFL, 0))));
    flags.NONBLOCK = nonblocking;
    _ = try posix.fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(flags)));
}

const Reader = struct {
    cfg: Config,
    listener: std.net.Server,
    queue: *JobQueue,
    handback: *Handback,
    conns: std.ArrayListUnmanaged(Conn) = .{},
    pollfds: std.ArrayListUnmanaged(posix.pollfd) = .{},
    returned: std.ArrayListUnmanaged(Returned) = .{},

    /// pollfds[0] is the listener, pollfds[1] the handback pipe, then conns.
    const fixed_fds = 2;

    fn run(self: *Reader) noreturn {
        while (true) {
            self.pollfds.clearRetainingCapacity();
            self.pollfds.append(allocator, .{ .fd = self.listener.stream.handle, .events = posix.POLL.IN, .revents = 0 }) catch @panic("OOM");
            self.pollfds.append(allocator, .{ .fd = self.handback.wake_r, .events = posix.POLL.IN, .revents = 0 }) catch @panic("OOM");
            for (self.conns.items) |conn| {
                self.pollfds.append(allocator, .{ .fd = conn.stream.handle, .events = posix.POLL.IN, .revents = 0 }) catch @panic("OOM");
            }

            _ = posix.poll(self.pollfds.items, self.pollTimeoutMs()) catch continue;
            const now = std.time.Instant.now() catch unreachable;

            // Walk backwards: removing conns[i] (swapRemove) only moves an
            // already-visited element into slot i.
            var i = self.conns.items.len;
            while (i > 0) {
                i -= 1;
                if (self.pollfds.items[i + fixed_fds].revents != 0) {
                    if (!self.onReadable(i, now)) continue;
                }
                self.checkDeadline(i, now);
            }

            if (self.pollfds.items[1].revents & posix.POLL.IN != 0) self.takeReturned(now);
            if (self.pollfds.items[0].revents & posix.POLL.IN != 0) self.acceptAll(now);
        }
    }

    fn limitNs(self: *const Reader) u64 {
        return @as(u64, self.cfg.read_timeout_ms) * std.time.ns_per_ms;
    }

    /// Deadline reference: accept time while reading the head, last progress
    /// while reading the body.
    fn deadlineBase(conn: *const Conn) std.time.Instant {
        return if (conn.body_start == null) conn.accepted else conn.last_progress;
    }

    fn pollTimeoutMs(self: *const Reader) i32 {
        if (self.conns.items.len == 0) return -1;
        const now = std.time.Instant.now() catch unreachable;
        var min_left: u64 = self.limitNs();
        for (self.conns.items) |*conn| {
            const elapsed = now.since(deadlineBase(conn));
            min_left = @min(min_left, self.limitNs() -| elapsed);
        }
        return @intCast(@min(min_left / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
    }

    fn acceptAll(self: *Reader, now: std.time.Instant) void {
        while (true) {
            const fd = posix.accept(self.listener.stream.handle, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC) catch return;
            const stream = std.net.Stream{ .handle = fd };
            if (self.conns.items.len >= self.cfg.max_connections) {
                sendErrorClose(stream, "503 Service Unavailable", "Too many connections");
                stream.close();
                continue;
            }
            var nodelay: c_int = 1;
            _ = c_lib.setsockopt(fd, c_lib.IPPROTO_TCP, c_lib.TCP_NODELAY, &nodelay, @sizeOf(c_int));
            self.conns.append(allocator, .{ .stream = stream, .accepted = now, .last_progress = now }) catch {
                stream.close();
                return;
            };
        }
    }

    /// Re-register keep-alive connections that workers have answered.
    fn takeReturned(self: *Reader, now: std.time.Instant) void {
        var drain: [64]u8 = undefined;
        while (true) {
            const n = posix.read(self.handback.wake_r, &drain) catch break;
            if (n < drain.len) break;
        }
        self.handback.takeAll(&self.returned);
        defer self.returned.clearRetainingCapacity();
        for (self.returned.items) |*r| {
            var buf = r.buf;
            if (self.conns.items.len >= self.cfg.max_connections or
                std.meta.isError(setNonblocking(r.stream.handle, true)))
            {
                r.stream.close();
                buf.deinit(allocator);
                continue;
            }
            self.conns.append(allocator, .{ .stream = r.stream, .buf = buf, .accepted = now, .last_progress = now }) catch {
                r.stream.close();
                buf.deinit(allocator);
                continue;
            };
            // Pipelined bytes may already hold a complete request.
            if (buf.items.len > 0) _ = self.advance(self.conns.items.len - 1, 0);
        }
    }

    /// Drop a connection, optionally answering with an error first.
    fn reject(self: *Reader, i: usize, status: ?[]const u8, msg: []const u8) void {
        var conn = self.conns.swapRemove(i);
        if (status) |st| sendErrorClose(conn.stream, st, msg);
        conn.stream.close();
        conn.buf.deinit(allocator);
    }

    fn checkDeadline(self: *Reader, i: usize, now: std.time.Instant) void {
        const conn = &self.conns.items[i];
        if (now.since(deadlineBase(conn)) < self.limitNs()) return;
        // A client that sent nothing just gets disconnected.
        self.reject(i, if (conn.buf.items.len > 0) "408 Request Timeout" else null, "Request not received in time");
    }

    /// Returns false if the connection was removed (rejected or dispatched).
    fn onReadable(self: *Reader, i: usize, now: std.time.Instant) bool {
        const conn = &self.conns.items[i];
        while (true) {
            conn.buf.ensureUnusedCapacity(allocator, 64 * 1024) catch {
                self.reject(i, "500 Internal Server Error", "OOM");
                return false;
            };
            const n = posix.read(conn.stream.handle, conn.buf.unusedCapacitySlice()) catch |err| switch (err) {
                error.WouldBlock => return true,
                else => {
                    self.reject(i, null, "");
                    return false;
                },
            };
            if (n == 0) {
                // EOF before the request was complete.
                if (conn.body_start != null) {
                    self.reject(i, "400 Bad Request", "Incomplete request body");
                } else if (conn.buf.items.len > 0) {
                    self.reject(i, "400 Bad Request", "Incomplete request head");
                } else {
                    self.reject(i, null, "");
                }
                return false;
            }
            const prev_len = conn.buf.items.len;
            conn.buf.items.len += n;
            conn.last_progress = now;
            if (!self.advance(i, prev_len)) return false;
        }
    }

    /// Parse whatever is buffered for conns[i]; bytes before `prev_len` were
    /// already scanned for the end of the head. Returns false if the
    /// connection was removed (rejected or dispatched).
    fn advance(self: *Reader, i: usize, prev_len: usize) bool {
        const conn = &self.conns.items[i];
        if (conn.body_start == null) {
            const search_from = prev_len -| 3;
            if (std.mem.indexOfPos(u8, conn.buf.items, search_from, "\r\n\r\n")) |idx| {
                if (idx + 4 > self.cfg.max_header_bytes) {
                    self.reject(i, "431 Request Header Fields Too Large", "Request head too large");
                    return false;
                }
                const head = parseHead(conn.buf.items[0..idx]) catch |err| {
                    switch (err) {
                        error.InvalidContentLength => self.reject(i, "400 Bad Request", "Invalid Content-Length"),
                        error.ChunkedUnsupported => self.reject(i, "411 Length Required", "Chunked transfer encoding not supported"),
                    }
                    return false;
                };
                if (head.content_length > self.cfg.max_body_bytes) {
                    self.reject(i, "413 Payload Too Large", "Request too large");
                    return false;
                }
                conn.body_start = idx + 4;
                conn.content_length = head.content_length;
                conn.keep_alive = head.keep_alive;
                conn.buf.ensureTotalCapacity(allocator, idx + 4 + head.content_length) catch {
                    self.reject(i, "500 Internal Server Error", "OOM");
                    return false;
                };
                // curl waits up to 1s for this before sending large bodies.
                if (head.expect_continue and conn.buf.items.len < idx + 4 + head.content_length) {
                    conn.stream.writeAll("HTTP/1.1 100 Continue\r\n\r\n") catch {};
                }
            } else if (conn.buf.items.len > self.cfg.max_header_bytes) {
                self.reject(i, "431 Request Header Fields Too Large", "Request head too large");
                return false;
            }
        }

        if (conn.body_start) |body_start| {
            if (conn.buf.items.len >= body_start + conn.content_length) {
                self.dispatch(i, body_start + conn.content_length);
                return false;
            }
        }
        return true;
    }

    fn dispatch(self: *Reader, i: usize, request_len: usize) void {
        var conn = self.conns.swapRemove(i);
        setNonblocking(conn.stream.handle, false) catch {
            conn.stream.close();
            conn.buf.deinit(allocator);
            return;
        };
        setSocketTimeouts(conn.stream.handle, self.cfg);
        const job = Job{ .stream = conn.stream, .data = conn.buf, .request_len = request_len, .keep_alive = conn.keep_alive };
        if (!self.queue.push(job)) {
            sendErrorClose(conn.stream, "503 Service Unavailable", "Server busy");
            conn.stream.close();
            conn.buf.deinit(allocator);
        }
    }
};

fn parseArgs() !Config {
    var cfg = Config{};
    var stuck_exit_given = false;
    var args = std.process.args();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                \\usage: mupdf-server [port] [options]
                \\  port                    TCP port (default 8080)
                \\  --workers N, -w N       worker threads (default: CPU count)
                \\  --queue N               complete requests waiting for a worker (default 1024)
                \\  --max-connections N     connections being read at once (default 1024)
                \\  --read-timeout-ms N     head must arrive / body must progress within N ms (default 10000)
                \\  --write-timeout-ms N    SO_SNDTIMEO for responses (default 10000)
                \\  --max-header-bytes N    request line + headers limit (default 16384)
                \\  --max-body-bytes N      Content-Length limit (default 52428800)
                \\  --store-mb N            total MuPDF resource store budget (default 256)
                \\  --batch-threads N       threads one /text-all request may use (default: CPU count)
                \\  --shared-store          workers share one store via fz_clone_context
                \\                          (default: independent context per worker)
                \\  --doc-cache N           per-worker cache of parsed documents, in MiB
                \\                          (default 64; 0 disables)
                \\  --doc-cache-entries N   max documents cached per worker (default 8)
                \\  --process-timeout-ms N  processing deadline per request; past it the client
                \\                          gets 422 "Processing deadline exceeded"
                \\                          (default 30000; 0 disables)
                \\  --stuck-exit-ms N       exit with status 70 if a worker is still busy N ms
                \\                          after its deadline fired, for a supervisor to
                \\                          restart the server (default 60000; 0 = never)
                \\  --pdf-only              open uploads as PDF only; anything else gets 400
                \\                          (default: MuPDF picks the format from the content)
                \\
            , .{});
            std.process.exit(0);
        }
        if (!std.mem.startsWith(u8, arg, "-")) {
            cfg.port = try std.fmt.parseInt(u16, arg, 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--shared-store")) {
            cfg.shared_store = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--pdf-only")) {
            cfg.pdf_only = true;
            continue;
        }
        const value = args.next() orelse return error.MissingValue;
        if (std.mem.eql(u8, arg, "--workers") or std.mem.eql(u8, arg, "-w")) {
            cfg.workers = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--queue")) {
            cfg.queue_capacity = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            cfg.max_connections = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--read-timeout-ms")) {
            cfg.read_timeout_ms = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--write-timeout-ms")) {
            cfg.write_timeout_ms = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--max-header-bytes")) {
            cfg.max_header_bytes = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--max-body-bytes")) {
            cfg.max_body_bytes = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--store-mb")) {
            cfg.store_mb = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--batch-threads")) {
            cfg.batch_threads = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--doc-cache")) {
            cfg.doc_cache_mb = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--doc-cache-entries")) {
            cfg.doc_cache_entries = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--process-timeout-ms")) {
            cfg.process_timeout_ms = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--stuck-exit-ms")) {
            cfg.stuck_exit_ms = try std.fmt.parseInt(u32, value, 10);
            stuck_exit_given = true;
        } else {
            return error.UnknownOption;
        }
    }
    if (cfg.workers == 0) cfg.workers = std.Thread.getCpuCount() catch 1;
    if (cfg.batch_threads == 0) cfg.batch_threads = std.Thread.getCpuCount() catch 1;
    if (cfg.queue_capacity == 0) cfg.queue_capacity = 1;
    if (cfg.max_connections == 0) cfg.max_connections = 1;
    // "Stuck" is measured from the deadline, so it needs one.
    if (cfg.process_timeout_ms == 0) {
        if (stuck_exit_given and cfg.stuck_exit_ms != 0) return error.StuckExitNeedsProcessTimeout;
        cfg.stuck_exit_ms = 0;
    }
    return cfg;
}

// ============================================
// Main
// ============================================

pub fn main() !void {
    const cfg = parseArgs() catch |err| {
        std.debug.print("Invalid arguments ({}); see --help\n", .{err});
        std.process.exit(2);
    };

    // Every worker gets its own context: either an independent one with a
    // slice of the store budget, or a clone of one lock-enabled base context.
    const store_bytes = cfg.store_mb << 20;
    var base_ctx: ?mupdf.Context = if (cfg.shared_store) try mupdf.Context.initThreadSafeWithStore(store_bytes) else null;
    defer if (base_ctx) |*b| b.deinit();

    const worker_ctxs = try allocator.alloc(mupdf.Context, cfg.workers);
    defer allocator.free(worker_ctxs);
    for (worker_ctxs) |*wctx| {
        wctx.* = if (base_ctx) |*b|
            try b.clone()
        else
            try mupdf.Context.initWithOptions(null, null, @max(store_bytes / cfg.workers, 16 << 20));
    }
    defer for (worker_ctxs) |*wctx| wctx.deinit();

    var queue = JobQueue{ .items = try allocator.alloc(Job, cfg.queue_capacity) };
    defer allocator.free(queue.items);

    const address = std.net.Address.parseIp4("0.0.0.0", cfg.port) catch unreachable;
    const listener = address.listen(.{ .reuse_address = true, .kernel_backlog = 1024, .force_nonblocking = true }) catch |err| {
        std.debug.print("Failed to bind port {d}: {}\n", .{ cfg.port, err });
        return;
    };

    const wake = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    var handback = Handback{ .wake_r = wake[0], .wake_w = wake[1] };

    // Each worker's document cache only ever uses that worker's context.
    const workers = try allocator.alloc(Worker, cfg.workers);
    defer allocator.free(workers);
    batch_spare_threads.store(cfg.batch_threads - 1, .monotonic);

    // One watchdog thread expires the workers' tokens at their deadlines.
    var deadline: ?Deadline = if (cfg.process_timeout_ms > 0) .{
        .timeout_ns = @as(u64, cfg.process_timeout_ms) * std.time.ns_per_ms,
        .clock = try std.time.Timer.start(),
    } else null;
    if (deadline) |*d| try d.watchdog.start();

    for (workers, worker_ctxs) |*w, *wctx| {
        w.* = .{ .cache = DocCache.init(wctx, cfg.doc_cache_mb << 20, cfg.doc_cache_entries), .queue = &queue, .handback = &handback };
        w.cache.pdf_only = cfg.pdf_only;
        if (deadline) |*d| {
            w.deadline = d;
            wctx.setCancelToken(&w.token);
        }
    }
    for (workers) |*w| {
        const t = try std.Thread.spawn(.{}, workerMain, .{w});
        t.detach();
    }
    if (deadline) |*d| {
        const t = try std.Thread.spawn(.{}, stuckMonitor, .{ workers, d, cfg.stuck_exit_ms });
        t.detach();
    }

    std.debug.print("\n  zig-mupdf server on http://localhost:{d} ({d} workers, {d} batch threads, {s} store, doc cache {d} MiB/{d} docs per worker, read timeout {d}ms, write timeout {d}ms, max header {d}B, process timeout {d}ms, stuck exit {d}ms, {s})\n\n", .{
        cfg.port, cfg.workers, cfg.batch_threads, if (cfg.shared_store) "shared" else "per-worker",
        cfg.doc_cache_mb, cfg.doc_cache_entries, cfg.read_timeout_ms,
        cfg.write_timeout_ms, cfg.max_header_bytes, cfg.process_timeout_ms, cfg.stuck_exit_ms,
        if (cfg.pdf_only) "PDF only" else "any format MuPDF recognises",
    });

    var reader = Reader{ .cfg = cfg, .listener = listener, .queue = &queue, .handback = &handback };
    reader.run();
}

// ============================================
// Tests (run by `zig build test`)
// ============================================

const testing = std.testing;
const sample_pdf_path = "tests/fixtures/sample.pdf";

/// sample.pdf with `suffix` appended (still a valid PDF, different bytes).
fn samplePdfVariant(suffix: []const u8) ![]u8 {
    const base = try std.fs.cwd().readFileAlloc(testing.allocator, sample_pdf_path, 10 << 20);
    defer testing.allocator.free(base);
    const out = try testing.allocator.alloc(u8, base.len + suffix.len);
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len..], suffix);
    return out;
}

/// Open `data` once uncached so the next open admits it to the cache.
fn prime(cache: *DocCache, data: []const u8) !void {
    var ref: DocCache.Ref = undefined;
    try cache.open(data, &ref);
    try testing.expect(ref.temp != null);
    cache.release(&ref);
}

fn openOk(cache: *DocCache, data: []const u8) !*mupdf.Document {
    var ref: DocCache.Ref = undefined;
    try cache.open(data, &ref);
    try testing.expect(ref.temp == null);
    ref.ok = true;
    cache.release(&ref);
    return ref.doc;
}

test "DocCache: repeat bytes hit, different bytes miss" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();

    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);
    const b = try samplePdfVariant("%b\n"); // same length, one byte differs
    defer testing.allocator.free(b);

    try prime(&cache, a);
    const da = try openOk(&cache, a);
    try testing.expectEqual(da, try openOk(&cache, a));
    try testing.expectEqual(@as(u64, 1), cache.hits);
    try prime(&cache, b);
    const db = try openOk(&cache, b);
    try testing.expect(da != db);
    try testing.expectEqual(@as(u64, 4), cache.misses);
    try testing.expectEqual(@as(usize, 2), cache.entries.items.len);
    try testing.expectEqual(@as(i32, 2), try db.pageCount());
}

test "DocCache: equal hash and length but different bytes is a miss" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();

    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);
    const b = try samplePdfVariant("%b\n");
    defer testing.allocator.free(b);

    try prime(&cache, a);
    const da = try openOk(&cache, a);
    // Forge a full 64-bit hash collision.
    cache.entries.items[0].hash = std.hash.XxHash3.hash(cache.seed, b);
    var ref: DocCache.Ref = undefined;
    try cache.open(b, &ref);
    try testing.expect(ref.doc != da);
    ref.ok = true;
    cache.release(&ref);
    try testing.expectEqual(@as(u64, 0), cache.hits);
    try testing.expectEqual(@as(u64, 3), cache.misses);
}

test "DocCache: cached document outlives the request buffer" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();

    // sample.pdf's pages are empty; this needs real page content.
    const a = try std.fs.cwd().readFileAlloc(testing.allocator, "examples/example.pdf", 50 << 20);
    defer testing.allocator.free(a);
    try prime(&cache, a);

    // Admit the document from a request buffer that is then clobbered and
    // freed, as the worker does after every response.
    const req = try testing.allocator.dupe(u8, a);
    const doc = try openOk(&cache, req);
    @memset(req, 0);
    testing.allocator.free(req);

    var ref: DocCache.Ref = undefined;
    try cache.open(a, &ref);
    try testing.expectEqual(doc, ref.doc);
    const n = @min(try ref.doc.pageCount(), 4);
    var i: i32 = 0;
    var fresh = try mupdf.Document.openFromMemory(&ctx, a, "application/pdf");
    defer fresh.deinit();
    var total: usize = 0;
    while (i < n) : (i += 1) {
        var want_page = try fresh.loadPage(i);
        defer want_page.deinit();
        const want = try want_page.getText(testing.allocator);
        defer testing.allocator.free(want);
        total += want.len;
        var page = try ref.doc.loadPage(i);
        defer page.deinit();
        const got = try page.getText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
    try testing.expect(total > 0);
    ref.ok = true;
    cache.release(&ref);
}

test "DocCache: LRU eviction by entry cap" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 2);
    defer cache.deinit();

    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);
    const b = try samplePdfVariant("%b\n");
    defer testing.allocator.free(b);
    const c = try samplePdfVariant("%c\n");
    defer testing.allocator.free(c);

    for ([_][]const u8{ a, b, c }) |d| try prime(&cache, d);
    _ = try openOk(&cache, a);
    _ = try openOk(&cache, b);
    _ = try openOk(&cache, a); // a is now more recent than b
    _ = try openOk(&cache, c); // evicts b
    try testing.expectEqual(@as(usize, 2), cache.entries.items.len);
    const hits = cache.hits;
    _ = try openOk(&cache, a);
    try testing.expectEqual(hits + 1, cache.hits);
    _ = try openOk(&cache, b);
    try testing.expectEqual(hits + 1, cache.hits); // b was evicted
}

test "DocCache: byte budget, oversize and disabled caches open per request" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);

    // Budget for exactly one copy of `a`.
    var one = DocCache.init(&ctx, DocCache.costOf(a.len), 8);
    defer one.deinit();
    const b = try samplePdfVariant("%b\n");
    defer testing.allocator.free(b);
    try prime(&one, a);
    _ = try openOk(&one, a);
    try prime(&one, b);
    _ = try openOk(&one, b);
    try testing.expectEqual(@as(usize, 1), one.entries.items.len);
    try testing.expect(one.used_bytes <= one.max_bytes);

    for ([_]usize{ 0, DocCache.costOf(a.len) - 1 }) |budget| {
        var cache = DocCache.init(&ctx, budget, 8);
        defer cache.deinit();
        var ref: DocCache.Ref = undefined;
        try cache.open(a, &ref);
        try testing.expect(ref.temp != null);
        try testing.expectEqual(@as(i32, 2), try ref.doc.pageCount());
        cache.release(&ref);
        try testing.expectEqual(@as(usize, 0), cache.entries.items.len);
    }
}

test "DocCache: failed request evicts its document" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();
    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);

    try prime(&cache, a);
    var ref: DocCache.Ref = undefined;
    try cache.open(a, &ref);
    try testing.expect(ref.temp == null);
    cache.release(&ref); // ok = false
    try testing.expectEqual(@as(usize, 0), cache.entries.items.len);
    try testing.expectEqual(@as(usize, 0), cache.used_bytes);
}

test "DocCache: documents are admitted on their second request only" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();

    // A stream of unique uploads never enters the cache or evicts a hot one.
    const hot = try samplePdfVariant("%hot\n");
    defer testing.allocator.free(hot);
    try prime(&cache, hot);
    const hot_doc = try openOk(&cache, hot);
    var buf: [16]u8 = undefined;
    for (0..2 * DocCache.seen_capacity) |i| {
        const u = try samplePdfVariant(try std.fmt.bufPrint(&buf, "%{d}\n", .{i}));
        defer testing.allocator.free(u);
        try prime(&cache, u);
    }
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);
    try testing.expectEqual(hot_doc, try openOk(&cache, hot));

    // A hash that fell out of the seen ring must be seen twice again.
    const first = try samplePdfVariant("%0\n");
    defer testing.allocator.free(first);
    try prime(&cache, first);
    _ = try openOk(&cache, first);
}

test "DocCache: unopenable bytes are not cached" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();
    var ref: DocCache.Ref = undefined;
    try testing.expectError(mupdf.Error.OpenFailed, cache.open("not a pdf", &ref));
    try testing.expectEqual(@as(usize, 0), cache.entries.items.len);
}

test "DocCache: page text is cached per document and page, within budget" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    const a = try samplePdfVariant("%a\n");
    defer testing.allocator.free(a);
    var cache = DocCache.init(&ctx, DocCache.costOf(a.len) + 64, 8);
    defer cache.deinit();

    try prime(&cache, a);
    var ref: DocCache.Ref = undefined;
    try cache.open(a, &ref);
    try testing.expect(cache.cachedText(&ref, 0) == null);
    cache.storeText(&ref, 0, "hello");
    try testing.expectEqualStrings("hello", cache.cachedText(&ref, 0).?);
    try testing.expect(cache.cachedText(&ref, 1) == null);
    cache.storeText(&ref, 1, "x" ** 100); // over budget: dropped
    try testing.expect(cache.cachedText(&ref, 1) == null);
    try testing.expect(cache.used_bytes <= cache.max_bytes);
    ref.ok = true;
    cache.release(&ref);

    // A temp (uncached) document never caches text.
    var none = DocCache.init(&ctx, 0, 8);
    defer none.deinit();
    try none.open(a, &ref);
    none.storeText(&ref, 0, "hello");
    try testing.expect(none.cachedText(&ref, 0) == null);
    none.release(&ref);
}

test "parseHead: keep-alive defaults and Connection header" {
    const cases = [_]struct { head: []const u8, keep: bool }{
        .{ .head = "GET / HTTP/1.1\r\nHost: x", .keep = true },
        .{ .head = "GET / HTTP/1.1\r\nConnection: close", .keep = false },
        .{ .head = "GET / HTTP/1.1\r\nconnection: Keep-Alive, Close", .keep = false },
        .{ .head = "GET / HTTP/1.0\r\nHost: x", .keep = false },
        .{ .head = "GET / HTTP/1.0\r\nConnection: keep-alive", .keep = true },
        .{ .head = "GET / HTTP/1.1\r\nConnection: Upgrade, keep-alive", .keep = true },
    };
    for (cases) |cs| try testing.expectEqual(cs.keep, (try parseHead(cs.head)).keep_alive);
    try testing.expectEqual(@as(usize, 42), (try parseHead("POST / HTTP/1.1\r\nContent-Length: 42")).content_length);
}

test "parseMultipart: fields are slices of the request body (no copy)" {
    const body = "--XyZ\r\nContent-Disposition: form-data; name=\"page\"\r\n\r\n3\r\n" ++
        "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.pdf\"\r\nContent-Type: application/pdf\r\n\r\n%PDF-1.4 data\r\n" ++
        "--XyZ--\r\n";
    const form = parseMultipart("multipart/form-data; boundary=XyZ", body);
    try testing.expectEqual(@as(i32, 3), form.page);
    const file = form.file_data.?;
    try testing.expectEqualStrings("%PDF-1.4 data", file);
    const lo = @intFromPtr(body.ptr);
    try testing.expect(@intFromPtr(file.ptr) >= lo and @intFromPtr(file.ptr) + file.len <= lo + body.len);
}

test "writeAll2: header and large body arrive intact across partial writes" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    const body = try testing.allocator.alloc(u8, 1 << 20); // > pipe buffer: forces partial writes
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31);

    const Sink = struct {
        fn run(fd: posix.fd_t, got: *std.ArrayListUnmanaged(u8)) void {
            var buf: [8192]u8 = undefined;
            while (true) {
                const n = posix.read(fd, &buf) catch return;
                if (n == 0) return;
                got.appendSlice(testing.allocator, buf[0..n]) catch return;
            }
        }
    };
    var got: std.ArrayListUnmanaged(u8) = .{};
    defer got.deinit(testing.allocator);
    const t = try std.Thread.spawn(.{}, Sink.run, .{ fds[0], &got });
    try writeAll2(fds[1], "HEAD\r\n\r\n", body);
    posix.close(fds[1]);
    t.join();
    try testing.expectEqualStrings("HEAD\r\n\r\n", got.items[0..8]);
    try testing.expectEqualSlices(u8, body, got.items[8..]);
}

/// Run handleTextAll on `data` and return the response body with the
/// "threads" value masked out (it depends on who extracted the text).
fn textAllBody(cache: *DocCache, data: []const u8, start: ?i32, end: ?i32, threads: *usize) ![]u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile("resp", .{ .read = true });
    defer f.close();
    var out = Out{ .stream = .{ .handle = f.handle } };
    handleTextAll(cache, &out, .{ .file_data = data, .start = start, .end = end });
    try testing.expect(out.ok);
    try f.seekTo(0);
    const resp = try f.readToEndAlloc(testing.allocator, 1 << 24);
    defer testing.allocator.free(resp);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    const body = resp[(std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return error.NoBody) + 4 ..];
    const key = "\"threads\":";
    const i = (std.mem.indexOf(u8, body, key) orelse return error.NoThreads) + key.len;
    var j = i;
    while (j < body.len and std.ascii.isDigit(body[j])) j += 1;
    threads.* = try std.fmt.parseInt(usize, body[i..j], 10);
    return std.mem.concat(testing.allocator, u8, &.{ body[0..i], "N", body[j..] });
}

test "handleTextAll: cached pages are served from the cache, identical to the batch" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    const data = try std.fs.cwd().readFileAlloc(testing.allocator, "tests/fixtures/multipage.pdf", 1 << 24);
    defer testing.allocator.free(data);
    const saved = batch_spare_threads.load(.monotonic);
    batch_spare_threads.store(1, .monotonic);
    defer batch_spare_threads.store(saved, .monotonic);

    // Uncached server: the reference body.
    var off = DocCache.init(&ctx, 0, 8);
    defer off.deinit();
    var threads: usize = 0;
    const want = try textAllBody(&off, data, null, null, &threads);
    defer testing.allocator.free(want);
    try testing.expect(threads >= 1);
    try testing.expect(std.mem.indexOf(u8, want, "\"failed\":0,") != null);

    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();
    // 1st sighting: not cached. 2nd: admitted, batch fills the text cache.
    // 3rd: every page from the cache, no batch.
    for ([_]bool{ true, true, false }) |expect_batch| {
        const got = try textAllBody(&cache, data, null, null, &threads);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
        try testing.expectEqual(expect_batch, threads > 0);
    }
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);

    // A sub-range from the cache matches the uncached sub-range.
    const want_range = try textAllBody(&off, data, 1, 2, &threads);
    defer testing.allocator.free(want_range);
    const got_range = try textAllBody(&cache, data, 1, 2, &threads);
    defer testing.allocator.free(got_range);
    try testing.expectEqualStrings(want_range, got_range);
    try testing.expectEqual(@as(usize, 0), threads);

    // Partly cached (only page 0, as /text would leave it): the batch fills
    // the rest and the body is still identical.
    var partial = DocCache.init(&ctx, 64 << 20, 8);
    defer partial.deinit();
    try prime(&partial, data);
    var ref: DocCache.Ref = undefined;
    try partial.open(data, &ref);
    {
        var page = try ref.doc.loadPage(0);
        defer page.deinit();
        const t = try page.getText(testing.allocator);
        defer testing.allocator.free(t);
        partial.storeText(&ref, 0, t);
    }
    ref.ok = true;
    partial.release(&ref);
    const got_partial = try textAllBody(&partial, data, null, null, &threads);
    defer testing.allocator.free(got_partial);
    try testing.expectEqualStrings(want, got_partial);
    try testing.expect(threads > 0);
    const got_all = try textAllBody(&partial, data, null, null, &threads);
    defer testing.allocator.free(got_all);
    try testing.expectEqualStrings(want, got_all);
    try testing.expectEqual(@as(usize, 0), threads);
}

test "handleTextAll: range errors on a cached document match the batch" {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    const data = try std.fs.cwd().readFileAlloc(testing.allocator, "tests/fixtures/multipage.pdf", 1 << 24);
    defer testing.allocator.free(data);
    var cache = DocCache.init(&ctx, 64 << 20, 8);
    defer cache.deinit();
    try prime(&cache, data);
    _ = try openOk(&cache, data); // second sighting: now cached
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);

    var off = DocCache.init(&ctx, 0, 8);
    defer off.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ranges = [_][2]?i32{ .{ -1, null }, .{ 1000, null }, .{ 2, 1 } };
    for (ranges) |r| {
        var bodies: [2][]u8 = undefined;
        for ([_]*DocCache{ &off, &cache }, 0..) |c, k| {
            const f = try tmp.dir.createFile("resp", .{ .read = true, .truncate = true });
            defer f.close();
            var out = Out{ .stream = .{ .handle = f.handle } };
            handleTextAll(c, &out, .{ .file_data = data, .start = r[0], .end = r[1] });
            try f.seekTo(0);
            bodies[k] = try f.readToEndAlloc(testing.allocator, 1 << 20);
        }
        defer for (bodies) |b| testing.allocator.free(b);
        try testing.expect(std.mem.startsWith(u8, bodies[0], "HTTP/1.1 400 "));
        try testing.expectEqualStrings(bodies[0], bodies[1]);
    }
    // A client error does not evict the document.
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);
}

// ---- Processing deadline and --pdf-only (KHU-28) ----

const slow_pdf_path = "tests/fixtures/slow/nested_forms.pdf";
const xps_loop_path = "tests/fixtures/malformed_xps_closepath_loop.xps";

/// A worker as main() sets it up, without the thread: its MuPDF context
/// allocates through the leak-checking allocator, and `request` serves one
/// request on it the way workerMain does.
const TestWorker = struct {
    tracking: mupdf.testing.TrackingAllocator,
    ctx: mupdf.Context,
    queue: JobQueue,
    handback: Handback,
    deadline: Deadline,
    worker: Worker,
    tmp: testing.TmpDir,

    const Setup = struct {
        timeout_ms: u32 = 30_000,
        pdf_only: bool = false,
        /// Leak-check MuPDF's allocations. Off for workers that lay out
        /// EPUB/HTML/Office files: HarfBuzz creates process-wide singletons
        /// through whichever context shapes text first and keeps them until
        /// exit, which is not a per-request leak.
        leak_check: bool = true,
    };

    /// In place: the worker points at its own context, token and watchdog.
    fn init(self: *TestWorker, setup: Setup) !void {
        const timeout_ms = setup.timeout_ms;
        const pdf_only = setup.pdf_only;
        self.tracking = mupdf.testing.TrackingAllocator.init(testing.allocator);
        self.ctx = try mupdf.Context.initWithOptions(if (setup.leak_check) self.tracking.fzAlloc() else null, null, 32 << 20);
        mupdf.c.c.fz_set_warning_callback(self.ctx.ptr, null, null);
        mupdf.c.c.fz_set_error_callback(self.ctx.ptr, null, null);
        self.queue = .{ .items = &.{} };
        self.handback = .{ .wake_r = -1, .wake_w = -1 };
        self.deadline = .{ .timeout_ns = @as(u64, timeout_ms) * std.time.ns_per_ms, .clock = try std.time.Timer.start() };
        self.worker = .{ .cache = DocCache.init(&self.ctx, 64 << 20, 8), .queue = &self.queue, .handback = &self.handback };
        self.worker.cache.pdf_only = pdf_only;
        self.tmp = testing.tmpDir(.{});
        if (timeout_ms > 0) {
            try self.deadline.watchdog.start();
            self.worker.deadline = &self.deadline;
            self.ctx.setCancelToken(&self.worker.token);
        }
    }

    /// Fails the test if MuPDF still holds memory after everything is closed.
    fn deinit(self: *TestWorker) !void {
        self.deadline.watchdog.stop();
        self.worker.cache.deinit();
        self.ctx.deinit();
        self.tmp.cleanup();
        try testing.expectEqual(@as(usize, 0), self.tracking.live_blocks);
    }

    /// POST `data` to `path` and return the whole response. Caller frees.
    fn request(self: *TestWorker, path: []const u8, data: []const u8) ![]u8 {
        const raw = try std.fmt.allocPrint(testing.allocator, "POST {s} HTTP/1.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, data.len, data });
        defer testing.allocator.free(raw);
        const f = try self.tmp.dir.createFile("resp", .{ .read = true, .truncate = true });
        defer f.close();
        var out = Out{ .stream = .{ .handle = f.handle } };
        serveWithDeadline(&self.worker, &out, raw);
        try testing.expect(out.ok);
        // Between requests the worker is idle and its token is as good as new.
        try testing.expectEqual(@as(u64, 0), self.worker.busy_since_ns.load(.monotonic));
        try testing.expect(!self.worker.token.isCancelled());
        try testing.expect(!self.worker.token.armed);
        try f.seekTo(0);
        return f.readToEndAlloc(testing.allocator, 1 << 26);
    }

    fn expectStatus(self: *TestWorker, path: []const u8, data: []const u8, status: []const u8) !void {
        const resp = try self.request(path, data);
        defer testing.allocator.free(resp);
        const line = resp[0 .. std.mem.indexOf(u8, resp, "\r\n") orelse resp.len];
        try testing.expectEqualStrings(status, line["HTTP/1.1 ".len..]);
    }
};

fn readFixture(path: []const u8) ![]u8 {
    return std.fs.cwd().readFileAlloc(testing.allocator, path, 1 << 24);
}

test "process deadline: a page that never finishes gets 422 and the worker carries on" {
    var tw: TestWorker = undefined;
    try tw.init(.{ .timeout_ms = 50 });

    const sample = try readFixture("tests/fixtures/text_sample.pdf");
    defer testing.allocator.free(sample);
    const slow = try readFixture(slow_pdf_path);
    defer testing.allocator.free(slow);

    // A normal document, twice: the second request admits it to the cache.
    const before = try tw.request("/text", sample);
    defer testing.allocator.free(before);
    try testing.expect(std.mem.startsWith(u8, before, "HTTP/1.1 200 OK\r\n"));
    try tw.expectStatus("/text", sample, "200 OK");
    try testing.expectEqual(@as(usize, 1), tw.worker.cache.entries.items.len);

    const want = "HTTP/1.1 " ++ deadline_status ++ "\r\n";
    const want_body = "{\"error\":\"" ++ deadline_message ++ "\"}";
    for ([_][]const u8{ "/text", "/render", "/text-all", "/text", "/render", "/text-all" }) |path| {
        var timer = try std.time.Timer.start();
        const resp = try tw.request(path, slow);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, want));
        try testing.expect(std.mem.endsWith(u8, resp, want_body));
        // 50 ms deadline; without it these calls would run for years.
        try testing.expect(timer.read() < 5 * std.time.ns_per_s);
        // The slow document is seen again and again, but a document whose
        // request failed never stays in the cache.
        try testing.expectEqual(@as(usize, 1), tw.worker.cache.entries.items.len);
    }

    // /info does not interpret pages, so the same file is fine there.
    try tw.expectStatus("/info", slow, "200 OK");

    // The worker, its context and its cache are intact: same answer as
    // before, served from the cached document.
    const hits = tw.worker.cache.hits;
    const after = try tw.request("/text", sample);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expect(tw.worker.cache.hits > hits);
    try tw.expectStatus("/render", sample, "200 OK");
    try tw.expectStatus("/text-all", sample, "200 OK");

    try tw.deinit();
}

test "process deadline: off (0) and generous deadlines change nothing" {
    const sample = try readFixture("tests/fixtures/multipage.pdf");
    defer testing.allocator.free(sample);

    var bodies: [2][3][]u8 = undefined;
    for ([_]u32{ 0, 60_000 }, 0..) |timeout_ms, k| {
        var tw: TestWorker = undefined;
        try tw.init(.{ .timeout_ms = timeout_ms });
        for ([_][]const u8{ "/text", "/info", "/render" }, 0..) |path, i| bodies[k][i] = try tw.request(path, sample);
        try tw.deinit();
    }
    defer for (bodies) |set| {
        for (set) |b| testing.allocator.free(b);
    };
    for (bodies[0], bodies[1]) |off, on| {
        try testing.expect(std.mem.startsWith(u8, off, "HTTP/1.1 200 OK\r\n"));
        try testing.expectEqualStrings(off, on);
    }
}

test "the KHU-28 reproducer is answered promptly through the server" {
    // An unpatched MuPDF loops forever inside one page element, where it does
    // not poll the cookie: only the fix helps there, not the deadline.
    if (!mupdf.build_options.mupdf_patches) return error.SkipZigTest;

    const hang = try readFixture(xps_loop_path);
    defer testing.allocator.free(hang);

    var tw: TestWorker = undefined;
    try tw.init(.{});
    var timer = try std.time.Timer.start();
    for ([_][]const u8{ "/text", "/render", "/text-all", "/info" }) |path| try tw.expectStatus(path, hang, "200 OK");
    try testing.expect(timer.read() < 5 * std.time.ns_per_s);
    try tw.deinit();

    // With --pdf-only it is not even opened.
    try tw.init(.{ .pdf_only = true });
    for ([_][]const u8{ "/text", "/render", "/text-all", "/info" }) |path| try tw.expectStatus(path, hang, "400 Bad Request");
    try tw.deinit();
}

test "--pdf-only: only PDFs are opened" {
    const others = [_][]const u8{
        "tests/fixtures/formats/sample.cbz",
        "tests/fixtures/formats/sample.docx",
        "tests/fixtures/formats/sample.epub",
        "tests/fixtures/formats/sample.fb2",
        "tests/fixtures/formats/sample.html",
        "tests/fixtures/formats/sample.png",
        "tests/fixtures/formats/sample.svg",
        "tests/fixtures/formats/sample.xps",
    };
    const endpoints = [_][]const u8{ "/info", "/text", "/text-all", "/render" };

    var strict: TestWorker = undefined;
    try strict.init(.{ .pdf_only = true });
    var loose: TestWorker = undefined;
    try loose.init(.{ .leak_check = false });

    var opened_loose: usize = 0;
    for (others) |path| {
        const data = try readFixture(path);
        defer testing.allocator.free(data);
        for (endpoints) |endpoint| {
            // Twice, so the second request goes through the cache admission path.
            try strict.expectStatus(endpoint, data, "400 Bad Request");
            try strict.expectStatus(endpoint, data, "400 Bad Request");
        }
        // Without the flag MuPDF opens the upload as what it really is.
        const resp = try loose.request("/info", data);
        defer testing.allocator.free(resp);
        if (std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n")) {
            try testing.expect(std.mem.indexOf(u8, resp, "\"is_pdf\":false") != null);
            opened_loose += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), strict.worker.cache.entries.items.len);
    // XPS, SVG, CBZ and PNG in every build; EPUB, FB2, HTML and DOCX with -Dhtml.
    try testing.expectEqual(@as(usize, if (mupdf.build_options.html) 8 else 4), opened_loose);

    // PDFs are served exactly as without the flag.
    const pdf = try readFixture("tests/fixtures/multipage.pdf");
    defer testing.allocator.free(pdf);
    for (endpoints) |endpoint| {
        const a = try strict.request(endpoint, pdf);
        defer testing.allocator.free(a);
        const b = try loose.request(endpoint, pdf);
        defer testing.allocator.free(b);
        try testing.expect(std.mem.startsWith(u8, a, "HTTP/1.1 200 OK\r\n"));
        // /text-all reports how many threads it used, which varies.
        if (!std.mem.eql(u8, endpoint, "/text-all")) try testing.expectEqualStrings(a, b);
    }

    try strict.deinit();
    try loose.deinit();
}
