//! Dump the plain text of every page of the given documents, for
//! scripts/text_parity.py to compare with PyMuPDF.
//!
//!   zig build text-parity-dump -- <out_dir> [--mode=MODE] [--password=PW] <file>...
//!
//! Writes `<out_dir>/<file name>.p<N>.txt` per page. A document that cannot
//! be opened gives `<file name>.open_error`, a page that cannot be extracted
//! `<file name>.p<N>.error`.
//!
//! `text-parity-dump --features` prints the build options of the binary.
//!
//! Modes: `default` is `getTextAs(.text_pymupdf, TextOptions.pymupdf)`, which
//! is PyMuPDF's `get_text("text")`; `dehyphenate` adds `.dehyphenate`; `plain`
//! turns off `preserve_ligatures` and `preserve_whitespace`; `mupdf` is
//! `getText`.

const std = @import("std");
const mupdf = @import("mupdf");

const Mode = enum { default, dehyphenate, plain, mupdf };

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--features")) {
        // One "name=0|1" per line: the build options this binary was built with.
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "cjk_fonts={d}\nhtml={d}\n", .{
            @intFromBool(mupdf.build_options.cjk_fonts),
            @intFromBool(mupdf.build_options.html),
        });
        try std.fs.File.stdout().writeAll(text);
        return;
    }
    if (args.len < 3) {
        std.debug.print("usage: text-parity-dump <out_dir> [--mode=default|dehyphenate|plain|mupdf] [--password=PW] <file>...\n", .{});
        std.process.exit(2);
    }

    var out_dir = try std.fs.cwd().makeOpenPath(args[1], .{});
    defer out_dir.close();

    var ctx = try mupdf.Context.init();
    defer ctx.deinit();

    var mode: Mode = .default;
    var password: []const u8 = "";
    for (args[2..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--mode=")) {
            mode = std.meta.stringToEnum(Mode, arg["--mode=".len..]) orelse return error.InvalidMode;
        } else if (std.mem.startsWith(u8, arg, "--password=")) {
            password = arg["--password=".len..];
        } else {
            try dump(allocator, &ctx, out_dir, arg, mode, password);
        }
    }
}

fn dump(allocator: std.mem.Allocator, ctx: *mupdf.Context, out_dir: std.fs.Dir, path: []const u8, mode: Mode, password: []const u8) !void {
    const name = std.fs.path.basename(path);
    var name_buf: [std.fs.max_name_bytes]u8 = undefined;

    var doc = openDocument(ctx, path, password) catch {
        try out_dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&name_buf, "{s}.open_error", .{name}), .data = "" });
        return;
    };
    defer doc.deinit();

    const count = doc.pageCount() catch 0;
    var n: i32 = 0;
    while (n < count) : (n += 1) {
        const text = pageText(allocator, &doc, n, mode) catch {
            try out_dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&name_buf, "{s}.p{d}.error", .{ name, n }), .data = "" });
            continue;
        };
        defer allocator.free(text);
        try out_dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&name_buf, "{s}.p{d}.txt", .{ name, n }), .data = text });
    }
}

fn openDocument(ctx: *mupdf.Context, path: []const u8, password: []const u8) !mupdf.Document {
    var doc = try mupdf.Document.open(ctx, path);
    errdefer doc.deinit();
    if (try doc.needsPassword() and !try doc.authenticate(password)) return error.WrongPassword;
    return doc;
}

fn pageText(allocator: std.mem.Allocator, doc: *mupdf.Document, n: i32, mode: Mode) ![]u8 {
    var page = try doc.loadPage(n);
    defer page.deinit();
    var options = mupdf.TextOptions.pymupdf;
    switch (mode) {
        .default => {},
        .dehyphenate => options.dehyphenate = true,
        .plain => {
            options.preserve_ligatures = false;
            options.preserve_whitespace = false;
        },
        .mupdf => return page.getText(allocator),
    }
    return page.getTextAs(.text_pymupdf, allocator, options);
}
