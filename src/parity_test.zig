//! Tests for the PyMuPDF-parity API (see docs/FEATURE_PARITY.md).
//!
//! Expected values marked "PyMuPDF" were produced by PyMuPDF 2.2
//! (MuPDF 1.28.6) on the same fixture.

const std = @import("std");
const testing = std.testing;
const Context = @import("context.zig").Context;
const Error = @import("error.zig").Error;
const document = @import("document.zig");
const text_modes = @import("text_modes.zig");
const Document = document.Document;
const Rect = document.Rect;
const TextOptions = document.TextOptions;

const text_pdf = "tests/fixtures/text_sample.pdf";
const image_pdf = "tests/fixtures/image_sample.pdf";
const multipage_pdf = "tests/fixtures/multipage.pdf";
const form_pdf = "tests/fixtures/form_sample.pdf";

fn expectNear(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.01);
}

fn reopen(ctx: *Context, bytes: []const u8) !Document {
    return Document.openFromMemory(ctx, bytes, "application/pdf");
}

fn pageText(doc: *Document, page_num: i32) ![]u8 {
    var page = try doc.loadPage(page_num);
    defer page.deinit();
    return page.getText(testing.allocator);
}

// ============================================================================
// Text modes
// ============================================================================

test "Page.getWords matches PyMuPDF get_text('words')" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    var list = try page.getWords(testing.allocator, .{});
    defer list.deinit();
    const words = list.words;

    // PyMuPDF: 18 words; (72.0, 59.1, 99.336, 75.588, 'Hello', 0, 0, 0),
    // (102.672, 59.1, 134.004, 75.588, 'World', 0, 0, 1), ..., ('a', 1, 0, 2)
    try testing.expectEqual(@as(usize, 18), words.len);
    try testing.expectEqualStrings("Hello", words[0].text);
    try expectNear(72.0, words[0].bbox.x0);
    try expectNear(59.1, words[0].bbox.y0);
    try expectNear(99.336, words[0].bbox.x1);
    try expectNear(75.588, words[0].bbox.y1);
    try testing.expectEqualStrings("World", words[1].text);
    try expectNear(102.672, words[1].bbox.x0);
    try testing.expectEqual(@as(u32, 1), words[1].word_no);
    try testing.expectEqualStrings("a", words[4].text);
    try testing.expectEqual(@as(u32, 1), words[4].block_no);
    try testing.expectEqual(@as(u32, 0), words[4].line_no);
    try testing.expectEqual(@as(u32, 2), words[4].word_no);
}

test "Page.getBlocks matches PyMuPDF get_text('blocks')" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    var list = try page.getBlocks(testing.allocator, .{});
    defer list.deinit();
    try testing.expect(list.blocks.len >= 3);
    try testing.expectEqualStrings("Hello World\n", list.blocks[0].text);
    try testing.expectEqualStrings("This is a test document for zig-mupdf.\n", list.blocks[1].text);
    try testing.expectEqual(@as(u32, 1), list.blocks[1].block_no);
    try testing.expectEqual(document.BlockType.text, list.blocks[1].block_type);
    try expectNear(72.0, list.blocks[1].bbox.x0);
    try expectNear(79.1, list.blocks[1].bbox.y0);
    try expectNear(272.076, list.blocks[1].bbox.x1);
    try expectNear(95.588, list.blocks[1].bbox.y1);
}

test "Page.getBlocks describes image blocks like PyMuPDF" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, image_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    var list = try page.getBlocks(testing.allocator, .{ .preserve_images = true });
    defer list.deinit();
    try testing.expectEqual(@as(usize, 2), list.blocks.len);
    try testing.expectEqual(document.BlockType.image, list.blocks[0].block_type);
    try testing.expectEqualStrings("<image: DeviceRGB, width: 8, height: 8, bpc: 8>", list.blocks[0].text);
    try expectNear(100.0, list.blocks[0].bbox.x0);
    try expectNear(292.0, list.blocks[0].bbox.y1);
    try testing.expectEqualStrings("Image test page\n", list.blocks[1].text);
    try testing.expectEqual(@as(u32, 1), list.blocks[1].block_no);
}

test "TextLine.spans reports font, size and colour" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    var text_page = try page.extractText(.{});
    defer text_page.deinit();

    var blocks = text_page.blocks();
    const block = blocks.next().?;
    var lines = block.lines();
    const line = lines.next().?;
    var spans = line.spans();
    const span = spans.next().?;
    try testing.expect(spans.next() == null);

    // PyMuPDF: {"size": 12.0, "flags": 0, "font": "Helvetica", "color": 0,
    //  "alpha": 255, "text": "Hello World", "origin": [72.0, 72.0]}
    try testing.expectEqualStrings("Helvetica", span.font.name());
    try expectNear(12.0, span.size);
    try testing.expectEqual(@as(u32, 0), span.flags);
    try testing.expectEqual(@as(u32, 0), span.color);
    try testing.expectEqual(@as(u8, 255), span.alpha);
    try expectNear(72.0, span.origin.x);
    try expectNear(72.0, span.origin.y);
    try testing.expectEqual(@as(usize, 11), span.len);
    try testing.expect(!span.isBold() and !span.isItalic());
    const text = try span.getText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Hello World", text);
}

test "Page.getTextAs json follows the PyMuPDF dict layout" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    const json = try page.getTextAs(.json, testing.allocator, .{});
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    try testing.expectEqual(@as(f64, 612), jsonNumber(root.get("width").?));
    try testing.expectEqual(@as(f64, 792), jsonNumber(root.get("height").?));
    const block = root.get("blocks").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 0), block.get("type").?.integer);
    try testing.expectEqual(@as(i64, 0), block.get("number").?.integer);
    const line = block.get("lines").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 0), line.get("wmode").?.integer);
    try testing.expectEqual(@as(f64, 1), jsonNumber(line.get("dir").?.array.items[0]));
    const span = line.get("spans").?.array.items[0].object;
    try testing.expectEqualStrings("Hello World", span.get("text").?.string);
    try testing.expectEqualStrings("Helvetica", span.get("font").?.string);
    try testing.expectEqual(@as(f64, 12), jsonNumber(span.get("size").?));
    try testing.expectEqual(@as(i64, 255), span.get("alpha").?.integer);
    // PyMuPDF: "ascender": 1.075, "descender": -0.299
    try testing.expectApproxEqAbs(@as(f64, 1.075), jsonNumber(span.get("ascender").?), 0.001);
    try testing.expectApproxEqAbs(@as(f64, -0.299), jsonNumber(span.get("descender").?), 0.001);
    try testing.expectApproxEqAbs(@as(f64, 134.004), jsonNumber(span.get("bbox").?.array.items[2]), 0.01);
}

fn jsonNumber(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => std.math.nan(f64),
    };
}

test "Page.getTextAs rawjson lists characters" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, image_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    const json = try page.getTextAs(.rawjson, testing.allocator, .{ .preserve_images = true });
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    const blocks = parsed.value.object.get("blocks").?.array.items;
    try testing.expectEqual(@as(usize, 2), blocks.len);
    // PyMuPDF: {"type":1,"number":0,"bbox":[100,92,300,292],"width":8,"height":8,
    //  "colorspace":3,"xres":96,"yres":96,"bpc":8,"transform":[200,0,-0,200,100,92]}
    const img = blocks[0].object;
    try testing.expectEqual(@as(i64, 1), img.get("type").?.integer);
    try testing.expectEqual(@as(i64, 8), img.get("width").?.integer);
    try testing.expectEqual(@as(i64, 3), img.get("colorspace").?.integer);
    try testing.expectEqual(@as(i64, 8), img.get("bpc").?.integer);
    try testing.expectEqual(@as(f64, 200), jsonNumber(img.get("transform").?.array.items[0]));

    const span = blocks[1].object.get("lines").?.array.items[0].object.get("spans").?.array.items[0].object;
    try testing.expect(span.get("text") == null);
    const chars = span.get("chars").?.array.items;
    try testing.expectEqual(@as(usize, "Image test page".len), chars.len);
    try testing.expectEqualStrings("I", chars[0].object.get("c").?.string);
    try testing.expectEqual(@as(f64, 100), jsonNumber(chars[0].object.get("origin").?.array.items[0]));
    // PyMuPDF: {"origin": (100.0, 320.0), "bbox": (...), "c": "I", "synthetic": False}
    try testing.expect(!chars[0].object.get("synthetic").?.bool);
}

test "Page.getTextAs html, xhtml and xml" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    const al = testing.allocator;

    const html = try page.getTextAs(.html, al, .{});
    defer al.free(html);
    try testing.expect(std.mem.startsWith(u8, html, "<div"));
    try testing.expect(std.mem.indexOf(u8, html, "Hello World") != null);

    const xhtml = try page.getTextAs(.xhtml, al, .{});
    defer al.free(xhtml);
    try testing.expect(std.mem.indexOf(u8, xhtml, "Hello World</") != null);

    const xml = try page.getTextAs(.xml, al, .{});
    defer al.free(xml);
    try testing.expect(std.mem.startsWith(u8, xml, "<page"));
    try testing.expect(std.mem.indexOf(u8, xml, "<char ") != null);

    const plain = try page.getTextAs(.text, al, .{});
    defer al.free(plain);
    try testing.expect(std.mem.startsWith(u8, plain, "Hello World"));
}

test "Page.getTextbox and TextOptions.clip restrict extraction to a rectangle" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    const al = testing.allocator;

    const first_line = Rect{ .x0 = 70, .y0 = 58, .x1 = 300, .y1 = 77 };
    const boxed = try page.getTextbox(first_line, al);
    defer al.free(boxed);
    try testing.expectEqualStrings("Hello World", std.mem.trim(u8, boxed, "\n"));

    var words = try page.getWords(al, .{ .clip = first_line });
    defer words.deinit();
    try testing.expectEqual(@as(usize, 2), words.words.len);
}

// ============================================================================
// Rendering and pixmaps
// ============================================================================

test "Page.render honours dpi, colorspace, alpha and clip" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    var gray = try page.render(.{ .dpi = 144, .colorspace = .gray });
    defer gray.deinit();
    try testing.expectEqual(@as(i32, 1224), gray.width());
    try testing.expectEqual(@as(i32, 1584), gray.height());
    try testing.expectEqual(@as(i32, 1), gray.components());
    try testing.expect(!gray.alpha());
    try testing.expectEqual(@as(i32, 144), gray.resolution().xres);

    var rgba = try page.render(.{ .alpha = true });
    defer rgba.deinit();
    try testing.expectEqual(@as(i32, 4), rgba.components());
    try testing.expect(rgba.alpha());
    // Transparent background: the top-left pixel has alpha 0.
    try testing.expectEqual(@as(u8, 0), rgba.samples()[3]);

    var cmyk = try page.render(.{ .colorspace = .cmyk });
    defer cmyk.deinit();
    try testing.expectEqual(@as(i32, 4), cmyk.components());
    try testing.expect(!cmyk.alpha());

    var clipped = try page.render(.{
        .matrix = document.Matrix.scale(2, 2),
        .clip = .{ .x0 = 72, .y0 = 50, .x1 = 172, .y1 = 100 },
    });
    defer clipped.deinit();
    try testing.expectEqual(@as(i32, 200), clipped.width());
    try testing.expectEqual(@as(i32, 100), clipped.height());

    try testing.expectError(Error.InvalidArgument, page.render(.{ .dpi = 0 }));
}

test "Page.render annots=false leaves annotations out" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    var annot = try page.createAnnotation(.square);
    annot.setRect(.{ .x0 = 300, .y0 = 300, .x1 = 400, .y1 = 400 });
    annot.setColor(.{ .r = 1, .g = 0, .b = 0 });
    annot.update();

    var with = try page.render(.{});
    defer with.deinit();
    var without = try page.render(.{ .annots = false });
    defer without.deinit();

    const n: usize = @intCast(with.stride() * with.height());
    try testing.expect(!std.mem.eql(u8, with.samples()[0..n], without.samples()[0..n]));
    // Without annotations the area of the square is blank paper.
    const off: usize = @intCast(300 * without.stride() + 300 * 3);
    try testing.expectEqual(@as(u8, 255), without.samples()[off]);
}

test "Pixmap.toJpeg, toPnm and convert" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    const al = testing.allocator;

    var pix = try page.render(.{});
    defer pix.deinit();

    const jpeg = try pix.toJpeg(al, 85);
    defer al.free(jpeg);
    try testing.expect(std.mem.startsWith(u8, jpeg, "\xFF\xD8\xFF"));
    try testing.expectError(Error.InvalidArgument, pix.toJpeg(al, 0));

    const pnm = try pix.toPnm(al);
    defer al.free(pnm);
    try testing.expect(std.mem.startsWith(u8, pnm, "P6"));

    var gray = try pix.convert(.gray, false);
    defer gray.deinit();
    try testing.expectEqual(@as(i32, 1), gray.components());
    try testing.expectEqual(pix.width(), gray.width());
    const pgm = try gray.toPnm(al);
    defer al.free(pgm);
    try testing.expect(std.mem.startsWith(u8, pgm, "P5"));

    var rgba = try page.render(.{ .alpha = true });
    defer rgba.deinit();
    try testing.expectError(Error.WriteFailed, rgba.toJpeg(al, 85));

    pix.setResolution(300, 300);
    try testing.expectEqual(@as(i32, 300), pix.resolution().yres);
}

// ============================================================================
// Saving, encryption, permissions
// ============================================================================

test "Document.saveToMemory round-trips" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, multipage_pdf);
    defer doc.deinit();
    const al = testing.allocator;

    const bytes = try doc.saveToMemory(al, .{ .garbage = 3, .use_objstms = true });
    defer al.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "%PDF-"));

    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    try testing.expectEqual(@as(i32, 3), try again.pageCount());
    try testing.expect(!again.hasEncryption());
    try testing.expect((try again.permissions()).copy);

    try testing.expectError(Error.InvalidArgument, doc.saveToMemory(al, .{ .incremental = true }));
    try testing.expectError(Error.InvalidArgument, doc.saveToMemory(al, .{ .garbage = 9 }));
}

test "Document.saveToMemory encrypts with passwords and permissions" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    const al = testing.allocator;

    var perms = document.Permissions.all;
    perms.copy = false;
    perms.modify = false;
    const bytes = try doc.saveToMemory(al, .{
        .encryption = .aes_256,
        .owner_password = "owner-secret",
        .user_password = "user-secret",
        .permissions = perms,
    });
    defer al.free(bytes);
    // The page text must not be readable in the file.
    try testing.expect(std.mem.indexOf(u8, bytes, "Hello World") == null);

    {
        var locked = try reopen(&ctx, bytes);
        defer locked.deinit();
        try testing.expect(locked.isEncrypted());
        try testing.expect(try locked.needsPassword());
        try testing.expect(!try locked.authenticate("wrong"));
        try testing.expect(try locked.authenticate("user-secret"));
        const p = try locked.permissions();
        try testing.expect(p.print);
        try testing.expect(!p.copy);
        try testing.expect(!p.modify);
        const text = try pageText(&locked, 0);
        defer al.free(text);
        try testing.expect(std.mem.startsWith(u8, text, "Hello World"));
    }
    {
        var owner = try reopen(&ctx, bytes);
        defer owner.deinit();
        try testing.expect(try owner.authenticate("owner-secret"));
        try testing.expect((try owner.permissions()).copy);

        // Decrypt: PyMuPDF doc.save(encryption=PDF_ENCRYPT_NONE).
        const plain = try owner.saveToMemory(al, .{ .encryption = .none });
        defer al.free(plain);
        var open_doc = try reopen(&ctx, plain);
        defer open_doc.deinit();
        try testing.expect(!open_doc.hasEncryption());
        try testing.expect(!try open_doc.needsPassword());
    }
}

test "SaveOptions.validate rejects unrepresentable passwords" {
    const long = "x" ** 128;
    try testing.expectError(Error.InvalidArgument, (document.SaveOptions{ .owner_password = long }).validate());
    try testing.expectError(Error.InvalidArgument, (document.SaveOptions{ .user_password = "a\x00b" }).validate());
    try (document.SaveOptions{ .user_password = "x" ** 127 }).validate();
}

test "Permissions bit mask round-trips" {
    var p = document.Permissions.none;
    p.print = true;
    p.form = true;
    const back = document.Permissions.fromBits(p.toBits());
    try testing.expectEqual(p, back);
    try testing.expectEqual(document.Permissions.all, document.Permissions.fromBits(document.Permissions.all.toBits()));
    // PyMuPDF: PDF_PERM_PRINT == 4, PDF_PERM_COPY == 16
    try testing.expectEqual(@as(i32, 4), (document.Permissions{ .modify = false, .copy = false, .annotate = false, .form = false, .accessibility = false, .assemble = false, .print_hq = false }).toBits());
}

// ============================================================================
// Page tree editing
// ============================================================================

test "Document.newPage inserts blank pages" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.createPdf(&ctx);
    defer doc.deinit();

    try doc.newPage(-1, 595, 842);
    try doc.newPage(0, 200, 100);
    try testing.expectEqual(@as(i32, 2), try doc.pageCount());
    {
        var first = try doc.loadPage(0);
        defer first.deinit();
        try expectNear(200, try first.width());
        try expectNear(100, try first.height());
    }
    try testing.expectError(Error.InvalidArgument, doc.newPage(-1, 0, 100));

    const bytes = try doc.saveToMemory(testing.allocator, .{});
    defer testing.allocator.free(bytes);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    try testing.expectEqual(@as(i32, 2), try again.pageCount());
}

test "Document.insertPdf merges page ranges" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var dst = try Document.open(&ctx, text_pdf);
    defer dst.deinit();
    var src = try Document.open(&ctx, multipage_pdf);
    defer src.deinit();

    // Append everything: [text, P1, P2, P3]
    try testing.expectEqual(@as(usize, 3), try dst.insertPdf(&src, .{}));
    try testing.expectEqual(@as(i32, 4), try dst.pageCount());
    // Pages 2..3 at the front, rotated: [P2, P3, text, P1, P2, P3]
    try testing.expectEqual(@as(usize, 2), try dst.insertPdf(&src, .{ .from_page = 1, .to_page = 2, .start_at = 0, .rotate = 90 }));
    // Reverse range at the end: [..., P3, P2]
    try testing.expectEqual(@as(usize, 2), try dst.insertPdf(&src, .{ .from_page = 2, .to_page = 1 }));
    try testing.expectEqual(@as(i32, 8), try dst.pageCount());

    try testing.expectError(Error.PageOutOfRange, dst.insertPdf(&src, .{ .from_page = 7 }));
    try testing.expectError(Error.InvalidArgument, dst.insertPdf(&dst, .{}));
    try testing.expectError(Error.InvalidArgument, dst.insertPdf(&src, .{ .rotate = 45 }));

    const bytes = try dst.saveToMemory(al, .{ .garbage = 3 });
    defer al.free(bytes);
    var merged = try reopen(&ctx, bytes);
    defer merged.deinit();
    try testing.expectEqual(@as(i32, 8), try merged.pageCount());

    const expected = [_][]const u8{ "Page 2", "Page 3", "Hello World", "Page 1", "Page 2", "Page 3", "Page 3", "Page 2" };
    for (expected, 0..) |prefix, i| {
        const text = try pageText(&merged, @intCast(i));
        defer al.free(text);
        try testing.expect(std.mem.startsWith(u8, text, prefix));
    }
    var rotated = try merged.loadPage(0);
    defer rotated.deinit();
    try testing.expectEqual(@as(i32, 90), rotated.rotation());
    var kept = try merged.loadPage(3);
    defer kept.deinit();
    try testing.expectEqual(@as(i32, 0), kept.rotation());
}

test "Document.insertPdf carries annotations when asked" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var src = try Document.open(&ctx, text_pdf);
    defer src.deinit();
    {
        var page = try src.loadPage(0);
        defer page.deinit();
        var annot = try page.createAnnotation(.text);
        annot.setRect(.{ .x0 = 100, .y0 = 100, .x1 = 120, .y1 = 120 });
        annot.setContents("carried over");
        annot.update();
    }

    var with = try Document.createPdf(&ctx);
    defer with.deinit();
    _ = try with.insertPdf(&src, .{});
    var without = try Document.createPdf(&ctx);
    defer without.deinit();
    _ = try without.insertPdf(&src, .{ .annots = false });

    try testing.expectEqual(@as(usize, 1), try countAnnots(&with));
    try testing.expectEqual(@as(usize, 0), try countAnnots(&without));
}

fn countAnnots(doc: *Document) !usize {
    var page = try doc.loadPage(0);
    defer page.deinit();
    var iter = page.getAnnotations() orelse return 0;
    var n: usize = 0;
    while (iter.next()) |annot| {
        if (annot.getType() == .text) try testing.expectEqualStrings("carried over", annot.getContents());
        n += 1;
    }
    return n;
}

test "Document.copyPage and movePage" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var doc = try Document.open(&ctx, multipage_pdf);
    defer doc.deinit();

    try doc.copyPage(0, -1); // [1, 2, 3, 1]
    try doc.movePage(2, 0); // [3, 1, 2, 1]
    try doc.movePage(0, -1); // [1, 2, 1, 3]
    try testing.expectError(Error.PageOutOfRange, doc.copyPage(9, 0));
    try testing.expectError(Error.PageOutOfRange, doc.movePage(-1, 0));

    const bytes = try doc.saveToMemory(al, .{});
    defer al.free(bytes);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    const expected = [_][]const u8{ "Page 1", "Page 2", "Page 1", "Page 3" };
    try testing.expectEqual(@as(i32, expected.len), try again.pageCount());
    for (expected, 0..) |prefix, i| {
        const text = try pageText(&again, @intCast(i));
        defer al.free(text);
        try testing.expect(std.mem.startsWith(u8, text, prefix));
    }
}

test "Page.setRotation" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    {
        var page = try doc.loadPage(0);
        defer page.deinit();
        try page.setRotation(90);
        try testing.expectEqual(@as(i32, 90), page.rotation());
        try testing.expectError(Error.InvalidArgument, page.setRotation(45));
    }
    const bytes = try doc.saveToMemory(testing.allocator, .{});
    defer testing.allocator.free(bytes);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    var page = try again.loadPage(0);
    defer page.deinit();
    try testing.expectEqual(@as(i32, 90), page.rotation());
    // A rotated letter page is landscape.
    try expectNear(792, try page.width());
}

// ============================================================================
// Table of contents
// ============================================================================

test "Document.setToc writes a nested outline" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var doc = try Document.open(&ctx, multipage_pdf);
    defer doc.deinit();

    const toc = [_]document.TocEntry{
        .{ .level = 1, .title = "Chapter 1", .page = 0 },
        .{ .level = 2, .title = "Section 1.1 \u{00e4}\u{4e2d}", .page = 1 },
        .{ .level = 3, .title = "Detail", .page = 1 },
        .{ .level = 1, .title = "Chapter 2", .page = 2 },
        .{ .level = 1, .title = "No target", .page = -1 },
    };
    try doc.setToc(&toc, al);

    try testing.expectError(Error.InvalidArgument, doc.setToc(&.{.{ .level = 2, .title = "x", .page = 0 }}, al));
    try testing.expectError(Error.PageOutOfRange, doc.setToc(&.{.{ .level = 1, .title = "x", .page = 3 }}, al));

    const bytes = try doc.saveToMemory(al, .{});
    defer al.free(bytes);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();

    var outline = again.loadOutline().?;
    defer outline.deinit();
    const entries = try outline.toList(al);
    defer al.free(entries);
    try testing.expectEqual(toc.len, entries.len);
    for (toc, entries) |want, got| {
        try testing.expectEqualStrings(want.title, got.item.title);
        try testing.expectEqual(want.level - 1, got.depth);
        try testing.expectEqual(want.page, got.item.page);
    }

    // An empty list removes the outline.
    try again.setToc(&.{}, al);
    const stripped = try again.saveToMemory(al, .{});
    defer al.free(stripped);
    var bare = try reopen(&ctx, stripped);
    defer bare.deinit();
    try testing.expect(bare.loadOutline() == null);
}

// ============================================================================
// Redaction
// ============================================================================

test "Page.applyRedactions removes the covered text for good" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var doc = try Document.open(&ctx, text_pdf);
    defer doc.deinit();
    {
        var page = try doc.loadPage(0);
        defer page.deinit();

        try testing.expect(!try page.applyRedactions(.{}));

        const hits = try page.search("Hello World", al);
        defer al.free(hits);
        try testing.expectEqual(@as(usize, 1), hits.len);
        var annot = try page.createAnnotation(.redact);
        annot.setRect(hits[0].quad.toRect());
        annot.update();

        try testing.expect(try page.applyRedactions(.{}));

        const text = try page.getText(al);
        defer al.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "Hello") == null);
        try testing.expect(std.mem.indexOf(u8, text, "This is a test document") != null);
        // The redaction annotation itself is gone.
        var iter = page.getAnnotations().?;
        try testing.expect(iter.next() == null);
    }

    const bytes = try doc.saveToMemory(al, .{ .garbage = 3, .decompress = true });
    defer al.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "Hello World") == null);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    const text = try pageText(&again, 0);
    defer al.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Hello") == null);
    try testing.expect(std.mem.indexOf(u8, text, "multiple lines") != null);
}

// ============================================================================
// Forms
// ============================================================================

fn findWidget(page: *document.Page, name: []const u8) !document.Widget {
    var iter = page.getWidgets() orelse return error.NoWidgets;
    while (iter.next()) |w| {
        const n = try w.getName(testing.allocator);
        defer testing.allocator.free(n);
        if (std.mem.eql(u8, n, name)) return w;
    }
    return error.WidgetNotFound;
}

test "Widget metadata: names, flags, max length, options" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var doc = try Document.open(&ctx, form_pdf);
    defer doc.deinit();
    try testing.expect(doc.isFormPdf());
    var page = try doc.loadPage(0);
    defer page.deinit();

    var count: usize = 0;
    var iter = page.getWidgets().?;
    while (iter.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 6), count);

    const zip = try findWidget(&page, "zip");
    try testing.expectEqual(document.WidgetType.text, zip.getType());
    try testing.expectEqual(@as(u32, 5), zip.getMaxLen());

    const locked = try findWidget(&page, "locked");
    try testing.expect(locked.isReadOnly());
    try testing.expectEqual(@as(u32, 1), locked.getFlags() & 1);
    try testing.expectEqualStrings("fixed", locked.getValue());

    const country = try findWidget(&page, "country");
    try testing.expectEqual(document.WidgetType.combobox, country.getType());
    const options = try country.getChoiceOptions(al);
    defer al.free(options);
    try testing.expectEqual(@as(usize, 3), options.len);
    try testing.expectEqualStrings("Germany", options[0]);
    try testing.expectEqualStrings("Japan", options[2]);

    var plain = try Document.open(&ctx, text_pdf);
    defer plain.deinit();
    try testing.expect(!plain.isFormPdf());
}

test "Widget setters fill a form that survives a save" {
    var ctx = try Context.init();
    defer ctx.deinit();
    const al = testing.allocator;
    var doc = try Document.open(&ctx, form_pdf);
    defer doc.deinit();
    {
        var page = try doc.loadPage(0);
        defer page.deinit();

        var name = try findWidget(&page, "name");
        try name.setTextValue("Ada Lovelace");
        try testing.expectEqualStrings("Ada Lovelace", name.getValue());

        var subscribe = try findWidget(&page, "subscribe");
        try testing.expect(!subscribe.isChecked());
        try subscribe.setChecked(true);
        try testing.expect(subscribe.isChecked());

        var country = try findWidget(&page, "country");
        try country.setChoiceValue("Japan");

        var colour = try findWidget(&page, "colour");
        try colour.setValue("Blue");

        var zip = try findWidget(&page, "zip");
        try zip.setValue("12345");

        // Type and read-only checks.
        var locked = try findWidget(&page, "locked");
        try testing.expectError(Error.InvalidArgument, locked.setTextValue("nope"));
        try testing.expectError(Error.InvalidArgument, name.setChecked(true));
        try testing.expectError(Error.InvalidArgument, subscribe.setTextValue("x"));
        try testing.expectError(Error.InvalidArgument, name.setChoiceValue("x"));
        try name.update();
    }

    const bytes = try doc.saveToMemory(al, .{});
    defer al.free(bytes);
    var again = try reopen(&ctx, bytes);
    defer again.deinit();
    var page = try again.loadPage(0);
    defer page.deinit();

    try testing.expectEqualStrings("Ada Lovelace", (try findWidget(&page, "name")).getValue());
    try testing.expectEqualStrings("12345", (try findWidget(&page, "zip")).getValue());
    try testing.expectEqualStrings("Japan", (try findWidget(&page, "country")).getValue());
    try testing.expectEqualStrings("Blue", (try findWidget(&page, "colour")).getValue());
    try testing.expectEqualStrings("fixed", (try findWidget(&page, "locked")).getValue());
    var subscribe = try findWidget(&page, "subscribe");
    try testing.expect(subscribe.isChecked());
    try subscribe.setValue("Off");
    try testing.expect(!subscribe.isChecked());

    // The filled-in values are drawn on the page; like PyMuPDF's get_text(),
    // `annots` picks them up, the default (page contents only) does not.
    var words = try page.getWords(al, TextOptions.pymupdf);
    defer words.deinit();
    var found_ada = false;
    var found_zip = false;
    for (words.words) |w| {
        if (std.mem.eql(u8, w.text, "Ada")) found_ada = true;
        if (std.mem.eql(u8, w.text, "12345")) found_zip = true;
    }
    try testing.expect(found_ada and found_zip);

    const contents_only = try page.getText(al);
    defer al.free(contents_only);
    try testing.expect(std.mem.indexOf(u8, contents_only, "Ada") == null);
}
