//! Dump `Page.getImages` and `Document.extractImage` results as JSON lines,
//! for scripts/image_parity.py to compare against PyMuPDF's
//! `page.get_images(full=True)` and `doc.extract_image(xref)`.
//!
//! Usage: zig build image-parity-dump -- <out_dir> <file.pdf>...
//! Set IMAGE_PARITY_PASSWORD to authenticate encrypted files.
//! Writes each extracted image to <out_dir>/<file index>_<xref>.<ext>.

const std = @import("std");
const mupdf = @import("mupdf");

fn quiet(_: ?*anyopaque, _: [*c]const u8) callconv(.c) void {}

fn writeHex(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeByte('"');
    for (bytes) |b| try out.print("{x:0>2}", .{b});
    try out.writeByte('"');
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);
    if (args.len < 3) {
        std.debug.print("usage: {s} <out_dir> <file.pdf>...\n", .{args[0]});
        std.process.exit(2);
    }
    const out_dir_path = args[1];
    try std.fs.cwd().makePath(out_dir_path);
    var out_dir = try std.fs.cwd().openDir(out_dir_path, .{});
    defer out_dir.close();

    var buf: [1 << 16]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buf);
    const out = &stdout.interface;

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();
    mupdf.c.c.fz_set_error_callback(ctx.ptr, quiet, null);
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, quiet, null);

    for (args[2..], 0..) |path, file_index| {
        try out.print("{{\"file\":{f}", .{std.json.fmt(path, .{})});
        var doc = mupdf.Document.open(&ctx, path) catch |err| {
            try out.print(",\"open_error\":\"{s}\"}}\n", .{@errorName(err)});
            continue;
        };
        defer doc.deinit();
        // needsPassword() after authenticate() would discard the key, so
        // only one of the two is called.
        const locked = if (std.posix.getenv("IMAGE_PARITY_PASSWORD")) |pw|
            !(doc.authenticate(pw) catch false)
        else
            doc.needsPassword() catch true;
        if (locked) {
            try out.writeAll(",\"encrypted\":true}\n");
            continue;
        }

        var xrefs = std.ArrayListUnmanaged(i32){};
        defer xrefs.deinit(alloc);

        const count = doc.pageCount() catch |err| {
            try out.print(",\"open_error\":\"{s}\"}}\n", .{@errorName(err)});
            continue;
        };
        try out.writeAll(",\"pages\":[");
        var pno: i32 = 0;
        while (pno < count) : (pno += 1) {
            if (pno > 0) try out.writeByte(',');
            var page = doc.loadPage(pno) catch |err| {
                try out.print("{{\"error\":\"{s}\"}}", .{@errorName(err)});
                continue;
            };
            defer page.deinit();
            const list = page.getImages(alloc) catch |err| {
                try out.print("{{\"error\":\"{s}\"}}", .{@errorName(err)});
                continue;
            };
            defer alloc.free(list);
            try out.writeAll("{\"images\":[");
            for (list, 0..) |img, i| {
                if (i > 0) try out.writeByte(',');
                try out.print("[{d},{d},{d},{d},{d},", .{ img.xref, img.smask, img.width, img.height, img.bpc });
                try writeHex(out, img.colorspace);
                try out.writeByte(',');
                try writeHex(out, img.alt_colorspace);
                try out.writeByte(',');
                try writeHex(out, img.ref_name);
                try out.writeByte(',');
                try writeHex(out, img.filter);
                try out.print(",{d}]", .{img.referencer});
                if (std.mem.indexOfScalar(i32, xrefs.items, img.xref) == null) try xrefs.append(alloc, img.xref);
            }
            try out.writeAll("]}");
        }
        try out.writeAll("],\"extract\":[");
        for (xrefs.items, 0..) |xref, i| {
            if (i > 0) try out.writeByte(',');
            var img = doc.extractImage(alloc, xref) catch |err| {
                try out.print("{{\"xref\":{d},\"error\":\"{s}\"}}", .{ xref, @errorName(err) });
                continue;
            };
            defer img.deinit(alloc);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(img.image, &digest, .{});
            var name_buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{d}_{d}.{s}", .{ file_index, xref, img.ext });
            try out_dir.writeFile(.{ .sub_path = name, .data = img.image });
            try out.print(
                "{{\"xref\":{d},\"ext\":\"{s}\",\"width\":{d},\"height\":{d},\"colorspace\":{d},\"bpc\":{d},\"xres\":{d},\"yres\":{d},\"smask\":{d},\"size\":{d},\"cs-name\":{f},\"sha256\":\"{s}\",\"path\":\"{s}\"}}",
                .{ xref, img.ext, img.width, img.height, img.colorspace, img.bpc, img.xres, img.yres, img.smask, img.size(), std.json.fmt(img.cs_name, .{}), std.fmt.bytesToHex(digest, .lower), name },
            );
        }
        try out.writeAll("]}\n");
        try out.flush();
    }
    try out.flush();
}
