//! Cooperative cancellation and deadlines for page operations.
//!
//! MuPDF can be asked to stop interpreting a page through a "cookie" that it
//! polls while it works. `CancelToken` wraps one, and `Watchdog` turns a
//! token into a deadline:
//!
//! ```zig
//! var token = mupdf.CancelToken{};
//! ctx.setCancelToken(&token);
//! defer ctx.setCancelToken(null);
//!
//! var watchdog = mupdf.Watchdog{};
//! try watchdog.start();
//! defer watchdog.stop();
//!
//! watchdog.arm(&token, 2 * std.time.ns_per_s);
//! defer watchdog.disarm(&token);
//! const text = page.getText(alloc) catch |err| switch (err) {
//!     error.Timeout => return, // took longer than 2 s
//!     else => return err,
//! };
//! ```
//!
//! Without a watchdog, `token.cancel()` from any thread does the same and the
//! operation fails with `error.Aborted`.
//!
//! ## What it covers
//!
//! While a token is attached to a `Context`, every call that interprets a page
//! on that context is stopped by it: `Page.getText`, `getTextAs`, `getWords`,
//! `getBlocks`, `getTextbox`, `extractText`, `search`, `render`, `toPixmap`,
//! `toPixmapWithMatrix`, `hasDrawings`, `countDrawings`, `getImageInfo` and
//! `countImages`. Calls that MuPDF cannot interrupt (`Document.loadPage`,
//! `Page.getImages`, `Document.extractImage`) check the token before they
//! start, so a loop over pages or images stops at its next step.
//!
//! A stopped call returns `error.Timeout` (deadline) or `error.Aborted`
//! (`cancel()`), never a partial result, and frees everything it had built.
//! The page, the document and the context stay valid: call `reset()` and
//! carry on, on the same page if you like.
//!
//! ## What it does not cover
//!
//! Cancellation is cooperative. MuPDF polls the cookie between content-stream
//! operators (PDF), display-list nodes and page elements (XPS), so a page with
//! an enormous or endlessly nested content stream is stopped within
//! microseconds. Work done inside one such step is not interruptible: opening
//! or repairing a document, decoding one image, rasterising one path, laying
//! out an EPUB/HTML document, and all of SVG. A deadline bounds those only at
//! the next step. An infinite loop inside one step (such as the XPS path bug
//! of KHU-28 before its fix) is not stopped at all; only ending the thread's
//! process is.
//!
//! ## Threads
//!
//! `cancel()` and the watchdog may fire from any thread. Everything else on a
//! token belongs to the thread that runs the operations. A token must not move
//! or go away while it is attached, armed or linked, and is attached to one
//! context at a time: MuPDF writes progress counters into the cookie, so two
//! threads must never run pages with the same token. To cancel several threads
//! at once give each its own token and `link` them to a shared parent, as
//! `mupdf.batch` does for `Options.cancel`.

const std = @import("std");
const c = @import("c.zig");
const Error = @import("error.zig").Error;

/// A cancellation flag that MuPDF polls while it interprets a page. See the
/// module documentation.
pub const CancelToken = struct {
    /// Shared with the C shims (mupdf_shim_cancel.h): the cookie MuPDF polls
    /// and the reason, which is the source of truth.
    raw: c.c.mupdf_shim_cancel = std.mem.zeroes(c.c.mupdf_shim_cancel),

    /// Guards the child list.
    mutex: std.Thread.Mutex = .{},
    first_child: ?*CancelToken = null,
    next_sibling: ?*CancelToken = null,

    /// Owned by the `Watchdog` this token is armed on (under its mutex).
    armed: bool = false,
    deadline_ns: u64 = 0,
    next_armed: ?*CancelToken = null,

    pub const State = enum {
        /// Not cancelled.
        active,
        /// `cancel()` was called.
        aborted,
        /// A deadline expired.
        timed_out,
    };

    /// Stop the operation running under this token (and any started later,
    /// until `reset`) with `error.Aborted`. Safe from any thread. Has no
    /// effect on a token that already fired.
    pub fn cancel(self: *CancelToken) void {
        self.fire(c.c.MUPDF_SHIM_CANCEL_ABORTED);
    }

    /// Like `cancel`, but operations fail with `error.Timeout`. This is what
    /// a `Watchdog` calls; use it to build your own deadline source.
    pub fn expire(self: *CancelToken) void {
        self.fire(c.c.MUPDF_SHIM_CANCEL_TIMEOUT);
    }

    fn fire(self: *CancelToken, reason: c_int) void {
        // The reason first: the shims treat a set `abort` without a reason as
        // not cancelled (see mupdf_shim_drawings.c).
        _ = @cmpxchgStrong(c_int, &self.raw.reason, c.c.MUPDF_SHIM_CANCEL_NONE, reason, .seq_cst, .seq_cst);
        @atomicStore(c_int, &self.raw.cookie.abort, 1, .seq_cst);

        self.mutex.lock();
        defer self.mutex.unlock();
        var child = self.first_child;
        while (child) |ch| : (child = ch.next_sibling) ch.fire(reason);
    }

    /// Make the token usable again after it fired. Call it from the thread
    /// that runs the operations, between operations, once the token is
    /// disarmed and nobody will `cancel` the finished work any more. Linked
    /// children are not reset.
    pub fn reset(self: *CancelToken) void {
        @atomicStore(c_int, &self.raw.reason, c.c.MUPDF_SHIM_CANCEL_NONE, .seq_cst);
        @atomicStore(c_int, &self.raw.cookie.abort, 0, .seq_cst);
    }

    pub fn state(self: *const CancelToken) State {
        return switch (@atomicLoad(c_int, &self.raw.reason, .seq_cst)) {
            c.c.MUPDF_SHIM_CANCEL_NONE => .active,
            c.c.MUPDF_SHIM_CANCEL_TIMEOUT => .timed_out,
            else => .aborted,
        };
    }

    pub fn isCancelled(self: *const CancelToken) bool {
        return self.state() != .active;
    }

    /// `error.Timeout` or `error.Aborted` if the token fired, else null.
    pub fn err(self: *const CancelToken) ?Error {
        return switch (self.state()) {
            .active => null,
            .aborted => Error.Aborted,
            .timed_out => Error.Timeout,
        };
    }

    /// Fail with `error.Timeout` / `error.Aborted` if the token fired. For
    /// your own loops between MuPDF calls.
    pub fn check(self: *const CancelToken) Error!void {
        if (self.err()) |e| return e;
    }

    /// Make `child` fire whenever this token fires (immediately, if it
    /// already has). Lets one token cancel work spread over several threads,
    /// each with its own token and context. `unlink` it before either token
    /// goes away.
    pub fn link(self: *CancelToken, child: *CancelToken) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        child.next_sibling = self.first_child;
        self.first_child = child;
        const reason = @atomicLoad(c_int, &self.raw.reason, .seq_cst);
        if (reason != c.c.MUPDF_SHIM_CANCEL_NONE) child.fire(reason);
    }

    /// Undo `link`. After it returns this token no longer touches `child`.
    pub fn unlink(self: *CancelToken, child: *CancelToken) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var slot = &self.first_child;
        while (slot.*) |ch| : (slot = &ch.next_sibling) {
            if (ch == child) {
                slot.* = ch.next_sibling;
                ch.next_sibling = null;
                return;
            }
        }
    }
};

/// The token attached to a raw MuPDF context, if any.
pub fn current(ctx: *c.c.fz_context) ?*CancelToken {
    const raw: *c.c.mupdf_shim_cancel = c.c.mupdf_shim_get_cancel(ctx) orelse return null;
    const token: *CancelToken = @fieldParentPtr("raw", raw);
    return token;
}

/// Fail if the context's token fired. Entry check for calls MuPDF cannot
/// interrupt.
pub fn check(ctx: *c.c.fz_context) Error!void {
    if (current(ctx)) |token| try token.check();
}

/// The error for a failed call: the cancellation, if the context's token
/// fired (that is then why the call failed), otherwise `fallback`.
pub fn errorOr(ctx: *c.c.fz_context, fallback: Error) Error {
    const token = current(ctx) orelse return fallback;
    return token.err() orelse fallback;
}

/// One background thread that expires tokens at their deadlines.
///
/// `arm` and `disarm` take one uncontended mutex and make no system call
/// (except to wake the thread when nothing else is armed), so arming around
/// every operation costs well under a microsecond. Deadlines are checked every
/// `tick_ns`, so a token fires up to one tick late.
///
/// A `Watchdog` must not move after `start` and must outlive every token
/// armed on it.
pub const Watchdog = struct {
    /// How often armed deadlines are checked.
    tick_ns: u64 = 2 * std.time.ns_per_ms,

    mutex: std.Thread.Mutex = .{},
    wake: std.Thread.Condition = .{},
    first: ?*CancelToken = null,
    stopping: bool = false,
    thread: ?std.Thread = null,
    timer: std.time.Timer = undefined,

    pub fn start(self: *Watchdog) !void {
        std.debug.assert(self.thread == null);
        self.timer = try std.time.Timer.start();
        self.stopping = false;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Stop the thread. Tokens still armed are left alone (never fired).
    pub fn stop(self: *Watchdog) void {
        const thread = self.thread orelse return;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.stopping = true;
            self.wake.signal();
        }
        thread.join();
        self.thread = null;
        var it = self.first;
        while (it) |token| {
            it = token.next_armed;
            token.armed = false;
            token.next_armed = null;
        }
        self.first = null;
    }

    /// Expire `token` once `timeout_ns` has passed, unless it is disarmed
    /// first. Arming an armed token replaces its deadline.
    pub fn arm(self: *Watchdog, token: *CancelToken, timeout_ns: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        token.deadline_ns = self.timer.read() +| timeout_ns;
        if (token.armed) return;
        token.armed = true;
        token.next_armed = self.first;
        const was_idle = self.first == null;
        self.first = token;
        if (was_idle) self.wake.signal();
    }

    /// Forget `token`'s deadline. Once this returns the watchdog will not
    /// fire the token (it may have fired it just before: check `state`).
    pub fn disarm(self: *Watchdog, token: *CancelToken) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.remove(token);
    }

    fn remove(self: *Watchdog, token: *CancelToken) void {
        if (!token.armed) return;
        var slot = &self.first;
        while (slot.*) |t| : (slot = &t.next_armed) {
            if (t == token) {
                slot.* = t.next_armed;
                break;
            }
        }
        token.armed = false;
        token.next_armed = null;
    }

    fn run(self: *Watchdog) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.stopping) {
            if (self.first == null) {
                self.wake.wait(&self.mutex);
                continue;
            }
            self.wake.timedWait(&self.mutex, self.tick_ns) catch {};
            if (self.stopping) break;
            const now = self.timer.read();
            var it = self.first;
            while (it) |token| {
                it = token.next_armed;
                if (now < token.deadline_ns) continue;
                self.remove(token);
                token.expire();
            }
        }
    }
};
