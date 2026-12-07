//! Shared by the fuzz loops (fuzz.zig, fuzz_xps.zig): hang detection and
//! cancellation at a chosen allocation.

const std = @import("std");
const mupdf = @import("mupdf");

/// Ends the process (exit 3) when the main loop stops making progress, so a
/// hang is reported with its iteration instead of looking like a slow run.
pub const HangMonitor = struct {
    timer: std.time.Timer,
    /// Longest one input may take.
    limit_s: u64,
    /// Where the main loop saves the input it is working on.
    input_path: []const u8,
    /// Iteration being processed, and when it started (ns on `timer`).
    iteration: std.atomic.Value(usize) = .init(0),
    started_ns: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    pub fn begin(self: *HangMonitor, iteration: usize) void {
        self.iteration.store(iteration, .monotonic);
        self.started_ns.store(self.timer.read(), .monotonic);
    }

    pub fn run(self: *HangMonitor) void {
        while (!self.done.load(.monotonic)) {
            std.Thread.sleep(200 * std.time.ns_per_ms);
            const elapsed = self.timer.read() -| self.started_ns.load(.monotonic);
            if (elapsed > self.limit_s * std.time.ns_per_s) {
                std.debug.print("HANG: iteration {d} has been running for more than {d} s; the input is {s}\n", .{ self.iteration.load(.monotonic), self.limit_s, self.input_path });
                std.process.exit(3);
            }
        }
    }
};

/// Fires the context's token at a chosen allocation
/// (`mupdf.testing.TrackingAllocator.on_alloc`).
pub const Tripwire = struct {
    token: mupdf.CancelToken = .{},
    /// Allocation count to fire at; 0 = disarmed.
    trip_at: usize = 0,

    pub fn onAlloc(user: ?*anyopaque, allocations: usize) void {
        const self: *Tripwire = @ptrCast(@alignCast(user.?));
        if (self.trip_at != 0 and allocations >= self.trip_at) {
            self.trip_at = 0;
            self.token.cancel();
        }
    }
};
