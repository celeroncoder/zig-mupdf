//! Tests for Page.getImages / Document.extractImage, the equivalents of
//! PyMuPDF `page.get_images(full=True)` / `doc.extract_image(xref)`.
//!
//! Expected values were produced by PyMuPDF 2.2 (MuPDF 1.28.6) on the same
//! files. tests/fixtures/images_mixed.pdf comes from
//! scripts/make_image_corpus.py; scripts/image_parity.py runs the full
//! comparison against PyMuPDF.

const std = @import("std");
const testing = std.testing;
const Context = @import("context.zig").Context;
const Error = @import("error.zig").Error;
const document = @import("document.zig");
const Document = document.Document;
const ImageInfo = document.ImageInfo;

const mixed_pdf = "tests/fixtures/images_mixed.pdf";

const Expected = struct { i32, i32, i32, i32, i32, []const u8, []const u8, []const u8, []const u8, i32 };

fn expectImages(expected: []const Expected, actual: []const ImageInfo) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try testing.expectEqual(e[0], a.xref);
        try testing.expectEqual(e[1], a.smask);
        try testing.expectEqual(e[2], a.width);
        try testing.expectEqual(e[3], a.height);
        try testing.expectEqual(e[4], a.bpc);
        try testing.expectEqualStrings(e[5], a.colorspace);
        try testing.expectEqualStrings(e[6], a.alt_colorspace);
        try testing.expectEqualStrings(e[7], a.ref_name);
        try testing.expectEqualStrings(e[8], a.filter);
        try testing.expectEqual(e[9], a.referencer);
    }
}

test "getImages matches PyMuPDF get_images(full=True), order and duplicates included" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, mixed_pdf);
    defer doc.deinit();

    var page = try doc.loadPage(0);
    defer page.deinit();
    const list = try page.getImages(testing.allocator);
    defer testing.allocator.free(list);
    // PyMuPDF: doc[0].get_images(full=True)
    try expectImages(&.{
        .{ 1, 0, 16, 12, 8, "DeviceRGB", "", "Im1", "DCTDecode", 0 },
        .{ 2, 0, 8, 8, 8, "DeviceGray", "", "Im2", "DCTDecode", 0 },
        .{ 3, 0, 10, 6, 8, "DeviceCMYK", "", "Im3", "DCTDecode", 0 },
        .{ 4, 0, 9, 7, 8, "DeviceRGB", "", "Im4", "FlateDecode", 0 },
        .{ 6, 5, 9, 7, 8, "DeviceRGB", "", "Im5", "FlateDecode", 0 },
        .{ 7, 0, 12, 10, 0, "", "", "Im6", "JPXDecode", 0 },
        .{ 1, 0, 16, 12, 8, "DeviceRGB", "", "Im7", "DCTDecode", 0 },
        .{ 8, 0, 4, 4, 8, "DeviceGray", "", "FImg", "FlateDecode", 9 },
        .{ 1, 0, 16, 12, 8, "DeviceRGB", "", "FJpeg", "DCTDecode", 9 },
    }, list);
    try testing.expectEqual(@as(i32, 3), list[0].components);

    // Inline images are not listed; only the XObject is.
    var page1 = try doc.loadPage(1);
    defer page1.deinit();
    const list1 = try page1.getImages(testing.allocator);
    defer testing.allocator.free(list1);
    try expectImages(&.{.{ 1, 0, 16, 12, 8, "DeviceRGB", "", "X", "DCTDecode", 0 }}, list1);
}

const ExpectedExtract = struct {
    xref: i32,
    ext: []const u8,
    width: i32,
    height: i32,
    colorspace: i32,
    xres: i32,
    bpc: i32 = 8,
    size: usize,
    smask: i32 = 0,
    cs_name: []const u8,
    sha256: []const u8,
    /// The stored stream is returned unchanged.
    passthrough: bool,
};

test "extractImage returns the same bytes and fields as PyMuPDF extract_image" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, mixed_pdf);
    defer doc.deinit();
    const file = try std.fs.cwd().readFileAlloc(testing.allocator, mixed_pdf, 1 << 20);
    defer testing.allocator.free(file);

    // PyMuPDF: doc.extract_image(xref) for every image xref.
    const cases = [_]ExpectedExtract{
        .{ .xref = 1, .ext = "jpeg", .width = 16, .height = 12, .colorspace = 3, .xres = 96, .size = 690, .cs_name = "DeviceRGB", .passthrough = true, .sha256 = "f31ea62806b78801e87c83d0e9579a94ca0a32470139898d82c685562dc2645d" },
        .{ .xref = 2, .ext = "jpeg", .width = 8, .height = 8, .colorspace = 1, .xres = 96, .size = 357, .cs_name = "DeviceGray", .passthrough = true, .sha256 = "5017dd079ffb3667f33a29e162ff22ee4ed6280d515de3a554060b6dca1a0610" },
        // CMYK JPEG: re-encoded (inverted CMYK, quality 95).
        .{ .xref = 3, .ext = "jpeg", .width = 10, .height = 6, .colorspace = 4, .xres = 96, .size = 801, .cs_name = "DeviceCMYK", .passthrough = false, .sha256 = "fa99548371e36be507edb3c6a0e046f0449317ed95df7e5a8674dfaa71ab30ed" },
        // Flate: PNG.
        .{ .xref = 4, .ext = "png", .width = 9, .height = 7, .colorspace = 3, .xres = 96, .size = 244, .cs_name = "DeviceRGB", .passthrough = false, .sha256 = "1525a430b108a986af86cc71fe323b98431c5f197a05784be64b7d44f8ddca00" },
        // Flate with an SMask: PNG of the base image, smask xref reported.
        .{ .xref = 6, .ext = "png", .width = 9, .height = 7, .colorspace = 3, .xres = 96, .size = 242, .smask = 5, .cs_name = "DeviceRGB", .passthrough = false, .sha256 = "77027664703737ae589a6ff27fde744660ce8ef054c3a1a07e62bbfcd85ee10e" },
        .{ .xref = 7, .ext = "jpx", .width = 12, .height = 10, .colorspace = 3, .xres = 72, .size = 327, .cs_name = "DeviceRGB", .passthrough = true, .sha256 = "4e036e483dbd6c647a28a532e093833273e1df4b1e69b88d373f5caa9f272179" },
        .{ .xref = 8, .ext = "png", .width = 4, .height = 4, .colorspace = 1, .xres = 96, .size = 106, .cs_name = "DeviceGray", .passthrough = false, .sha256 = "2238a812502423a7796b4bba8bfb342f76e7dbf67bbcd2f9f91fb32d95fdbd7e" },
    };
    for (cases) |e| {
        var img = try doc.extractImage(testing.allocator, e.xref);
        defer img.deinit(testing.allocator);
        try testing.expectEqualStrings(e.ext, img.ext);
        try testing.expectEqual(e.width, img.width);
        try testing.expectEqual(e.height, img.height);
        try testing.expectEqual(e.colorspace, img.colorspace);
        try testing.expectEqual(e.bpc, img.bpc);
        try testing.expectEqual(e.xres, img.xres);
        try testing.expectEqual(e.xres, img.yres);
        try testing.expectEqual(e.smask, img.smask);
        try testing.expectEqual(e.size, img.size());
        try testing.expectEqualStrings(e.cs_name, img.cs_name);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(img.image, &digest, .{});
        try testing.expectEqualStrings(e.sha256, &std.fmt.bytesToHex(digest, .lower));
        // Passthrough bytes are a verbatim copy of the stored stream.
        try testing.expectEqual(e.passthrough, std.mem.indexOf(u8, file, img.image) != null);
    }
}

test "extractImage rejects bad xrefs and non-images like PyMuPDF" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, mixed_pdf);
    defer doc.deinit();
    // PyMuPDF: 0 and 16 -> "bad xref"; 9..15 -> "not an image".
    for ([_]i32{ -1, 0, 16, std.math.maxInt(i32) }) |xref|
        try testing.expectError(Error.InvalidArgument, doc.extractImage(testing.allocator, xref));
    for ([_]i32{ 9, 12, 15 }) |xref|
        try testing.expectError(Error.InvalidArgument, doc.extractImage(testing.allocator, xref));

    // The SMask is an image of its own.
    var smask = try doc.extractImage(testing.allocator, 5);
    defer smask.deinit(testing.allocator);
    try testing.expectEqualStrings("png", smask.ext);
    try testing.expectEqualStrings("DeviceGray", smask.cs_name);
}

test "extractImage on a non-PDF document" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, "tests/fixtures/formats/sample.png");
    defer doc.deinit();
    try testing.expectError(Error.NotAPdf, doc.extractImage(testing.allocator, 1));
}

/// Build a one-page PDF listing `n_images` 1x1 gray images (plus one stencil
/// mask) and `n_names` extra names all pointing at the first image.
fn buildManyImagesPdf(allocator: std.mem.Allocator, n_images: usize, n_names: usize) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    const w = &out.writer;
    var offsets = std.ArrayListUnmanaged(usize){};
    defer offsets.deinit(allocator);

    try w.writeAll("%PDF-1.7\n");
    // 1: catalog, 2: pages, 3: page, 4: contents, 5..: images, then the mask.
    const first_image = 5;
    const mask = first_image + n_images;
    try offsets.append(allocator, out.written().len);
    try w.writeAll("1 0 obj\n<</Type/Catalog/Pages 2 0 R>>\nendobj\n");
    try offsets.append(allocator, out.written().len);
    try w.writeAll("2 0 obj\n<</Type/Pages/Count 1/Kids[3 0 R]>>\nendobj\n");
    try offsets.append(allocator, out.written().len);
    try w.writeAll("3 0 obj\n<</Type/Page/Parent 2 0 R/MediaBox[0 0 100 100]/Contents 4 0 R/Resources<</XObject<<");
    for (0..n_images) |i| try w.print("/I{d} {d} 0 R", .{ i, first_image + i });
    for (0..n_names) |i| try w.print("/S{d} {d} 0 R", .{ i, first_image });
    try w.print("/M {d} 0 R>>>>>>\nendobj\n", .{mask});
    try offsets.append(allocator, out.written().len);
    try w.writeAll("4 0 obj\n<</Length 0>>\nstream\nendstream\nendobj\n");
    for (0..n_images) |i| {
        try offsets.append(allocator, out.written().len);
        try w.print("{d} 0 obj\n<</Type/XObject/Subtype/Image/Width 1/Height 1/ColorSpace/DeviceGray/BitsPerComponent 8/Length 1>>\nstream\n", .{first_image + i});
        try w.writeByte(@truncate(i));
        try w.writeAll("\nendstream\nendobj\n");
    }
    try offsets.append(allocator, out.written().len);
    try w.print("{d} 0 obj\n<</Type/XObject/Subtype/Image/Width 8/Height 1/ImageMask true/Length 1>>\nstream\n\xf0\nendstream\nendobj\n", .{mask});

    const xref_pos = out.written().len;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{offsets.items.len + 1});
    for (offsets.items) |off| try w.print("{d:0>10} 00000 n \n", .{off});
    try w.print("trailer\n<</Size {d}/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ offsets.items.len + 1, xref_pos });
    return out.toOwnedSlice();
}

test "getImages has no fixed cap (more than 256 images on one page)" {
    const pdf = try buildManyImagesPdf(testing.allocator, 300, 300);
    defer testing.allocator.free(pdf);
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.openFromMemory(&ctx, pdf, "application/pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    const list = try page.getImages(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 601), list.len);

    // MuPDF keeps a dictionary with more than 100 keys sorted by name, so
    // that is the order PyMuPDF reports too.
    var names: [601][]const u8 = undefined;
    var name_store: [601][8]u8 = undefined;
    for (0..300) |i| names[i] = try std.fmt.bufPrint(&name_store[i], "I{d}", .{i});
    for (0..300) |i| names[300 + i] = try std.fmt.bufPrint(&name_store[300 + i], "S{d}", .{i});
    names[600] = "M";
    std.mem.sort([]const u8, &names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var mask_index: usize = 0;
    for (list, names, 0..) |img, name, i| {
        try testing.expectEqualStrings(name, img.ref_name);
        const xref: i32 = switch (name[0]) {
            'I' => 5 + try std.fmt.parseInt(i32, name[1..], 10),
            'S' => 5,
            else => blk: {
                mask_index = i;
                break :blk 305;
            },
        };
        try testing.expectEqual(xref, img.xref);
        try testing.expectEqual(@as(i32, 0), img.referencer);
    }
    const m = list[mask_index];
    try testing.expectEqualStrings("", m.colorspace);
    try testing.expectEqual(@as(i32, 0), m.bpc);

    // Every listed image extracts; the last of the 300 and the stencil mask.
    var last = try doc.extractImage(testing.allocator, 304);
    defer last.deinit(testing.allocator);
    try testing.expectEqualStrings("png", last.ext);
    var mask = try doc.extractImage(testing.allocator, m.xref);
    defer mask.deinit(testing.allocator);
    try testing.expectEqualStrings("png", mask.ext);
    try testing.expectEqualStrings("None", mask.cs_name); // PyMuPDF: 'None'
    try testing.expectEqual(@as(i32, 1), mask.colorspace);
    try testing.expectEqual(@as(i32, 1), mask.bpc);
}

test "getImages and extractImage report allocation failure" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, mixed_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(Error.OutOfMemory, page.getImages(failing.allocator()));
    for (0..2) |fail_index| {
        var f = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        try testing.expectError(Error.OutOfMemory, doc.extractImage(f.allocator(), 1));
    }
}

test "extractImage on an authenticated encrypted document returns the decrypted bytes" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, mixed_pdf);
    defer plain.deinit();
    const encrypted = try plain.saveToMemory(testing.allocator, .{
        .encryption = .aes_256,
        .owner_password = "o",
        .user_password = "u",
    });
    defer testing.allocator.free(encrypted);

    var doc = try Document.openFromMemory(&ctx, encrypted, "application/pdf");
    defer doc.deinit();
    try testing.expect(try doc.needsPassword());
    try testing.expect(try doc.authenticate("u"));
    // Do not call needsPassword() from here on: MuPDF retries the empty
    // password, which discards the key.
    for ([_]i32{ 1, 3, 4, 7 }) |xref| {
        var want = try plain.extractImage(testing.allocator, xref);
        defer want.deinit(testing.allocator);
        var got = try doc.extractImage(testing.allocator, xref);
        defer got.deinit(testing.allocator);
        try testing.expectEqualStrings(want.ext, got.ext);
        try testing.expectEqualSlices(u8, want.image, got.image);
    }
}
