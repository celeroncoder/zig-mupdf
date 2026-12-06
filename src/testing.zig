//! Test support: a MuPDF allocator that counts and can be leak-checked.
//!
//! MuPDF allocates with malloc by default, which no Zig leak checker sees.
//! `TrackingAllocator` is an `fz_alloc_context` backed by any Zig allocator,
//! so a context created with it reports MuPDF's leaks through, for example,
//! `std.testing.allocator`, and tells you how much is live at any point.
//!
//! ```zig
//! var tracking = mupdf.testing.TrackingAllocator.init(std.testing.allocator);
//! var ctx = try mupdf.Context.initWithOptions(tracking.fzAlloc(), null, 32 << 20);
//! defer ctx.deinit(); // then std.testing.allocator fails the test on a leak
//! ```
//!
//! `on_alloc` is called on every allocation with the running count. Tests use
//! it to cancel a `CancelToken` at an exact point inside a MuPDF call.

const std = @import("std");
const c = @import("c.zig");

pub const TrackingAllocator = struct {
    backing: std.mem.Allocator,
    fz: c.c.fz_alloc_context = undefined,
    /// Allocations made so far (malloc and growing/moving realloc calls).
    allocations: usize = 0,
    /// Blocks and bytes currently allocated.
    live_blocks: usize = 0,
    live_bytes: usize = 0,
    /// Called after `allocations` is incremented.
    on_alloc: ?*const fn (ctx: ?*anyopaque, allocations: usize) void = null,
    on_alloc_ctx: ?*anyopaque = null,

    // Each block is prefixed with its size, as Zig allocators need it back.
    const header = 16;
    const alignment: std.mem.Alignment = .@"16";

    pub fn init(backing: std.mem.Allocator) TrackingAllocator {
        return .{ .backing = backing };
    }

    /// The `fz_alloc_context` to give `Context.initWithOptions`. `self` must
    /// not move afterwards and must outlive the context.
    pub fn fzAlloc(self: *TrackingAllocator) *c.c.fz_alloc_context {
        self.fz = .{ .user = self, .malloc = malloc, .realloc = realloc, .free = free };
        return &self.fz;
    }

    fn from(user: ?*anyopaque) *TrackingAllocator {
        return @ptrCast(@alignCast(user.?));
    }

    fn sizeOf(ptr: *anyopaque) usize {
        const base: [*]u8 = @as([*]u8, @ptrCast(ptr)) - header;
        return std.mem.readInt(usize, base[0..@sizeOf(usize)], .little);
    }

    fn malloc(user: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        const self = from(user);
        const block = self.backing.alignedAlloc(u8, alignment, size + header) catch return null;
        std.mem.writeInt(usize, block[0..@sizeOf(usize)], size, .little);
        self.allocations += 1;
        self.live_blocks += 1;
        self.live_bytes += size;
        if (self.on_alloc) |hook| hook(self.on_alloc_ctx, self.allocations);
        return block.ptr + header;
    }

    fn realloc(user: ?*anyopaque, old: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        const ptr = old orelse return malloc(user, size);
        if (size == 0) {
            free(user, ptr);
            return null;
        }
        const self = from(user);
        const old_size = sizeOf(ptr);
        const base: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(ptr)) - header);
        const block = self.backing.realloc(base[0 .. old_size + header], size + header) catch return null;
        std.mem.writeInt(usize, block[0..@sizeOf(usize)], size, .little);
        self.allocations += 1;
        self.live_bytes = self.live_bytes - old_size + size;
        if (self.on_alloc) |hook| hook(self.on_alloc_ctx, self.allocations);
        return block.ptr + header;
    }

    fn free(user: ?*anyopaque, old: ?*anyopaque) callconv(.c) void {
        const ptr = old orelse return;
        const self = from(user);
        const size = sizeOf(ptr);
        const base: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(ptr)) - header);
        self.live_blocks -= 1;
        self.live_bytes -= size;
        self.backing.free(base[0 .. size + header]);
    }
};

test "TrackingAllocator: a context frees everything it allocated" {
    var tracking = TrackingAllocator.init(std.testing.allocator);
    {
        var ctx = try @import("context.zig").Context.initWithOptions(tracking.fzAlloc(), null, 8 << 20);
        defer ctx.deinit();
        try std.testing.expect(tracking.live_blocks > 0);
    }
    try std.testing.expect(tracking.allocations > 0);
    try std.testing.expectEqual(@as(usize, 0), tracking.live_blocks);
    try std.testing.expectEqual(@as(usize, 0), tracking.live_bytes);
}

/// One member of a `storedZip` archive.
pub const ZipEntry = struct { name: []const u8, data: []const u8 };

/// A ZIP archive with uncompressed members, so the bytes of every member are
/// in the file as they are (what a byte-level fuzzer wants).
pub fn storedZip(alloc: std.mem.Allocator, entries: []const ZipEntry) ![]u8 {
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(alloc);
    var central = std.ArrayListUnmanaged(u8){};
    defer central.deinit(alloc);

    for (entries) |e| {
        const crc = std.hash.Crc32.hash(e.data);
        const offset: u32 = @intCast(out.items.len);
        const size: u32 = @intCast(e.data.len);
        const name_len: u16 = @intCast(e.name.len);
        // version, flags, method (0 = stored), time, date (1980-01-01)
        const common = [_]u16{ 20, 0, 0, 0, 0x21 };

        try appendInt(&out, alloc, u32, 0x04034b50);
        for (common) |v| try appendInt(&out, alloc, u16, v);
        for ([_]u32{ crc, size, size }) |v| try appendInt(&out, alloc, u32, v);
        try appendInt(&out, alloc, u16, name_len);
        try appendInt(&out, alloc, u16, 0); // extra field
        try out.appendSlice(alloc, e.name);
        try out.appendSlice(alloc, e.data);

        try appendInt(&central, alloc, u32, 0x02014b50);
        try appendInt(&central, alloc, u16, 20); // version made by
        for (common) |v| try appendInt(&central, alloc, u16, v);
        for ([_]u32{ crc, size, size }) |v| try appendInt(&central, alloc, u32, v);
        try appendInt(&central, alloc, u16, name_len);
        // extra, comment, disk number, internal attributes
        for ([_]u16{ 0, 0, 0, 0 }) |v| try appendInt(&central, alloc, u16, v);
        try appendInt(&central, alloc, u32, 0); // external attributes
        try appendInt(&central, alloc, u32, offset);
        try central.appendSlice(alloc, e.name);
    }

    const central_offset: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, central.items);
    try appendInt(&out, alloc, u32, 0x06054b50);
    for ([_]u16{ 0, 0, @intCast(entries.len), @intCast(entries.len) }) |v| try appendInt(&out, alloc, u16, v);
    try appendInt(&out, alloc, u32, @intCast(central.items.len));
    try appendInt(&out, alloc, u32, central_offset);
    try appendInt(&out, alloc, u16, 0); // comment
    return out.toOwnedSlice(alloc);
}

fn appendInt(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try list.appendSlice(alloc, &buf);
}

/// A one-page XPS document whose page is `fixed_page_xml` (the content of
/// its `.fpage` part), in a stored ZIP. The other parts are those of
/// tests/fixtures/formats/sample.xps.
pub fn xpsDocument(alloc: std.mem.Allocator, fixed_page_xml: []const u8) ![]u8 {
    return storedZip(alloc, &.{
        .{ .name = "[Content_Types].xml", .data = "<?xml version=\"1.0\"?><Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"fdseq\" ContentType=\"application/vnd.ms-package.xps-fixeddocumentsequence+xml\"/><Default Extension=\"fdoc\" ContentType=\"application/vnd.ms-package.xps-fixeddocument+xml\"/><Default Extension=\"fpage\" ContentType=\"application/vnd.ms-package.xps-fixedpage+xml\"/><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/></Types>" },
        .{ .name = "_rels/.rels", .data = "<?xml version=\"1.0\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Type=\"http://schemas.microsoft.com/xps/2005/06/fixedrepresentation\" Target=\"/doc.fdseq\" Id=\"R0\"/></Relationships>" },
        .{ .name = "doc.fdseq", .data = "<FixedDocumentSequence xmlns=\"http://schemas.microsoft.com/xps/2005/06\"><DocumentReference Source=\"/doc.fdoc\"/></FixedDocumentSequence>" },
        .{ .name = "doc.fdoc", .data = "<FixedDocument xmlns=\"http://schemas.microsoft.com/xps/2005/06\"><PageContent Source=\"/p1.fpage\"/></FixedDocument>" },
        .{ .name = "p1.fpage", .data = fixed_page_xml },
    });
}

/// `xpsDocument` with one filled and stroked `<Path>` whose abbreviated
/// geometry is `path_data`.
pub fn xpsWithPathData(alloc: std.mem.Allocator, path_data: []const u8) ![]u8 {
    const page = try std.fmt.allocPrint(alloc, "<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" Width=\"200\" Height=\"100\" xml:lang=\"en\"><Path Data=\"{s}\" Fill=\"#FF0000\" Stroke=\"#0000FF\" StrokeThickness=\"2\"/></FixedPage>", .{path_data});
    defer alloc.free(page);
    return xpsDocument(alloc, page);
}
