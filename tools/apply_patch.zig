//! Build-time helper: apply a single-file unified diff to a vendored source
//! file and write the result somewhere else, so the MuPDF submodule itself
//! stays an unmodified upstream checkout (see patches/README.md).
//!
//! Usage: apply-patch <original> <patch> <output>
//!
//! Deliberately strict: every context and removed line of every hunk must
//! match the original exactly (a hunk may sit at a different line number, as
//! long as it matches in exactly one place at or after the previous hunk).
//! If upstream changes the code a patch touches, or ships the fix, the build
//! fails here with a message instead of compiling something unintended.

const std = @import("std");

const Hunk = struct {
    /// 0-based line the hunk claims to start at in the original.
    start: usize,
    /// Context and removed lines, in order: what the original must contain.
    old: []const []const u8,
    /// Context and added lines, in order: what replaces them.
    new: []const []const u8,
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("apply-patch: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Split into lines without their terminators. A trailing newline does not
/// produce a final empty line.
fn splitLines(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var lines = std.ArrayListUnmanaged([]const u8){};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(alloc, std.mem.trimRight(u8, line, "\r"));
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    return lines.toOwnedSlice(alloc);
}

fn parseHunks(alloc: std.mem.Allocator, patch_path: []const u8, patch: []const []const u8) ![]const Hunk {
    var hunks = std.ArrayListUnmanaged(Hunk){};
    var files: usize = 0;
    var i: usize = 0;
    while (i < patch.len) {
        const line = patch[i];
        if (std.mem.startsWith(u8, line, "+++ ")) files += 1;
        if (!std.mem.startsWith(u8, line, "@@ -")) {
            i += 1;
            continue;
        }
        // "@@ -309,7 +309,17 @@ ..."
        const rest = line[4..];
        const end = std.mem.indexOfAny(u8, rest, ", ") orelse fail("{s}:{d}: malformed hunk header", .{ patch_path, i + 1 });
        const start_1 = std.fmt.parseInt(usize, rest[0..end], 10) catch fail("{s}:{d}: malformed hunk header", .{ patch_path, i + 1 });
        i += 1;

        var old = std.ArrayListUnmanaged([]const u8){};
        var new = std.ArrayListUnmanaged([]const u8){};
        while (i < patch.len) : (i += 1) {
            const l = patch[i];
            if (l.len == 0) { // an empty context line whose single space was stripped
                try old.append(alloc, "");
                try new.append(alloc, "");
                continue;
            }
            switch (l[0]) {
                ' ' => {
                    try old.append(alloc, l[1..]);
                    try new.append(alloc, l[1..]);
                },
                '-' => try old.append(alloc, l[1..]),
                '+' => try new.append(alloc, l[1..]),
                '\\' => {}, // "\ No newline at end of file"
                else => break,
            }
        }
        if (old.items.len == 0) fail("{s}: a hunk without context lines cannot be placed safely", .{patch_path});
        try hunks.append(alloc, .{
            .start = start_1 -| 1,
            .old = try old.toOwnedSlice(alloc),
            .new = try new.toOwnedSlice(alloc),
        });
    }
    if (files != 1) fail("{s}: expected a patch for exactly one file, found {d}", .{ patch_path, files });
    if (hunks.items.len == 0) fail("{s}: no hunks found", .{patch_path});
    return hunks.toOwnedSlice(alloc);
}

fn matchesAt(orig: []const []const u8, at: usize, old: []const []const u8) bool {
    if (at + old.len > orig.len) return false;
    for (old, 0..) |want, k| {
        if (!std.mem.eql(u8, orig[at + k], want)) return false;
    }
    return true;
}

/// Where the hunk applies: the line it names if it matches there, otherwise
/// the only place at or after `from` where it matches.
fn locate(orig: []const []const u8, from: usize, hunk: Hunk) ?usize {
    if (hunk.start >= from and matchesAt(orig, hunk.start, hunk.old)) return hunk.start;
    var found: ?usize = null;
    var at = from;
    while (at + hunk.old.len <= orig.len) : (at += 1) {
        if (!matchesAt(orig, at, hunk.old)) continue;
        if (found != null) return null; // ambiguous
        found = at;
    }
    return found;
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args = try std.process.argsAlloc(alloc);
    if (args.len != 4) fail("usage: apply-patch <original> <patch> <output>", .{});
    const orig_path = args[1];
    const patch_path = args[2];
    const out_path = args[3];

    const max = 64 << 20;
    const orig_text = std.fs.cwd().readFileAlloc(alloc, orig_path, max) catch |e| fail("cannot read {s}: {s}", .{ orig_path, @errorName(e) });
    const patch_text = std.fs.cwd().readFileAlloc(alloc, patch_path, max) catch |e| fail("cannot read {s}: {s}", .{ patch_path, @errorName(e) });

    const orig = try splitLines(alloc, orig_text);
    const hunks = try parseHunks(alloc, patch_path, try splitLines(alloc, patch_text));

    var out = std.ArrayListUnmanaged(u8){};
    var pos: usize = 0;
    for (hunks, 0..) |hunk, n| {
        const at = locate(orig, pos, hunk) orelse fail(
            \\hunk {d} of {s} does not apply to {s}.
            \\The vendored source no longer matches what the patch was written against
            \\(submodule bumped, or the fix landed upstream). See patches/README.md:
            \\re-create the patch, or delete it and its entry in build.zig.
        , .{ n + 1, patch_path, orig_path });
        for (orig[pos..at]) |line| {
            try out.appendSlice(alloc, line);
            try out.append(alloc, '\n');
        }
        for (hunk.new) |line| {
            try out.appendSlice(alloc, line);
            try out.append(alloc, '\n');
        }
        pos = at + hunk.old.len;
    }
    for (orig[pos..]) |line| {
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }

    std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = out.items }) catch |e| fail("cannot write {s}: {s}", .{ out_path, @errorName(e) });
}
