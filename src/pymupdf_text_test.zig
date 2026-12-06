//! Tests for plain text in PyMuPDF's layout (`TextFormat.text_pymupdf`).
//!
//! The documents in tests/fixtures/pymupdf_text and the expected text next to
//! them (`<name>.json`) are written by `scripts/text_parity.py golden`; the
//! expected text is what PyMuPDF 2.2 (MuPDF 1.28.6) returns from
//! `page.get_text("text")` for every page, with its default flags and with
//! two other flag sets.

const std = @import("std");
const testing = std.testing;
const c = @import("c.zig");
const Context = @import("context.zig").Context;
const document = @import("document.zig");
const Document = document.Document;
const TextOptions = document.TextOptions;
const build_options = @import("build_options");

const corpus_dir = "tests/fixtures/pymupdf_text";

/// Corpus documents whose text differs from PyMuPDF unless the build option
/// in the second field is on; see "Known differences" in
/// docs/FEATURE_PARITY.md. Each has its own test below.
const KnownDifference = struct { name: []const u8, fixed_by: bool };
const known_differences = [_]KnownDifference{
    .{ .name = "cjk_not_embedded", .fixed_by = build_options.cjk_fonts },
    .{ .name = "rich_text_no_appearance", .fixed_by = build_options.html },
};

/// Layout of `<name>.json`. A null page of a variant equals the default page.
const Golden = struct {
    pymupdf: []const u8,
    mupdf: []const u8,
    text: struct {
        /// `page.get_text("text")`
        default: []const []const u8,
        /// `flags=TEXTFLAGS_TEXT | TEXT_DEHYPHENATE`
        dehyphenate: []const ?[]const u8,
        /// `flags=TEXTFLAGS_TEXT & ~(TEXT_PRESERVE_LIGATURES | TEXT_PRESERVE_WHITESPACE)`
        plain: []const ?[]const u8,
    },
};

fn loadGolden(comptime name: []const u8) !std.json.Parsed(Golden) {
    return loadGoldenFile(corpus_dir ++ "/" ++ name ++ ".json");
}

fn loadGoldenFile(path: []const u8) !std.json.Parsed(Golden) {
    const bytes = try std.fs.cwd().readFileAlloc(testing.allocator, path, 1 << 24);
    defer testing.allocator.free(bytes);
    return std.json.parseFromSlice(Golden, testing.allocator, bytes, .{ .allocate = .alloc_always });
}

fn pymupdfText(doc: *Document, page_num: i32, options: TextOptions) ![]u8 {
    var page = try doc.loadPage(page_num);
    defer page.deinit();
    return page.getTextAs(.text_pymupdf, testing.allocator, options);
}

fn expectPage(doc: *Document, page_num: usize, options: TextOptions, expected: []const u8) !void {
    const actual = try pymupdfText(doc, @intCast(page_num), options);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "text_pymupdf is byte-identical to PyMuPDF get_text('text') on the corpus" {
    var ctx = try Context.init();
    defer ctx.deinit();

    var dir = try std.fs.cwd().openDir(corpus_dir, .{ .iterate = true });
    defer dir.close();

    var documents: usize = 0;
    var pages: usize = 0;
    var entries = dir.iterate();
    next_file: while (try entries.next()) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const stem = entry.name[0 .. entry.name.len - ".json".len];
        for (known_differences) |known| {
            if (!known.fixed_by and std.mem.eql(u8, stem, known.name)) continue :next_file;
        }

        var json_buf: [std.fs.max_path_bytes]u8 = undefined;
        var doc_buf: [std.fs.max_path_bytes]u8 = undefined;
        pages += try expectDocumentMatchesGolden(
            &ctx,
            try std.fmt.bufPrint(&doc_buf, "{s}/{s}.pdf", .{ corpus_dir, stem }),
            try std.fmt.bufPrint(&json_buf, "{s}/{s}", .{ corpus_dir, entry.name }),
        );
        documents += 1;
    }

    // The corpus must not silently go missing.
    try testing.expect(documents >= 14);
    try testing.expect(pages >= 65);
}

/// Compare every page of a document, in the three flag settings, with the
/// PyMuPDF output stored in `json_path`. Returns the number of pages.
fn expectDocumentMatchesGolden(ctx: *Context, doc_path: []const u8, json_path: []const u8) !usize {
    const golden = try loadGoldenFile(json_path);
    defer golden.deinit();
    const text = golden.value.text;

    var doc = try Document.open(ctx, doc_path);
    defer doc.deinit();
    try testing.expectEqual(text.default.len, @as(usize, @intCast(try doc.pageCount())));

    var dehyphenate = TextOptions.pymupdf;
    dehyphenate.dehyphenate = true;
    var plain = TextOptions.pymupdf;
    plain.preserve_ligatures = false;
    plain.preserve_whitespace = false;

    for (text.default, text.dehyphenate, text.plain, 0..) |default, dehyphenated, plain_text, n| {
        errdefer std.debug.print("\nmismatch in {s}, page {d}\n", .{ doc_path, n });
        try expectPage(&doc, n, TextOptions.pymupdf, default);
        try expectPage(&doc, n, dehyphenate, dehyphenated orelse default);
        try expectPage(&doc, n, plain, plain_text orelse default);
    }
    return text.default.len;
}

test "reflowable documents (HTML, EPUB, FB2, TXT) give PyMuPDF's pages and text: needs -Dhtml" {
    // Without the HTML engine these formats do not open at all (see the
    // format matrix test in document.zig).
    if (!build_options.html) return error.SkipZigTest;

    var ctx = try Context.init();
    defer ctx.deinit();

    // PyMuPDF lays a reflowable document out at 400 x 600 points with 11 point
    // text when it opens it; `Document.open` does the same.
    const dir = corpus_dir ++ "/reflowable/";
    inline for (.{ "wrapped.html", "wrapped.epub", "wrapped.fb2", "wrapped.txt" }) |name| {
        _ = try expectDocumentMatchesGolden(&ctx, dir ++ name, dir ++ name ++ ".json");

        var doc = try Document.open(&ctx, dir ++ name);
        defer doc.deinit();
        var page = try doc.loadPage(0);
        defer page.deinit();
        const bounds = try page.bounds();
        try testing.expectApproxEqAbs(@as(f32, 400), bounds.x1 - bounds.x0, 0.01);
        try testing.expectApproxEqAbs(@as(f32, 600), bounds.y1 - bounds.y0, 0.01);
    }

    // The same from memory, the way the server opens an upload: MuPDF picks
    // the format from the content even when the caller says PDF.
    const bytes = try std.fs.cwd().readFileAlloc(testing.allocator, dir ++ "wrapped.epub", 1 << 20);
    defer testing.allocator.free(bytes);
    var doc = try Document.openFromMemory(&ctx, bytes, "application/pdf");
    defer doc.deinit();
    const golden = try loadGoldenFile(dir ++ "wrapped.epub.json");
    defer golden.deinit();
    try testing.expect(!doc.isPdf());
    try expectPage(&doc, 0, TextOptions.pymupdf, golden.value.text.default[0]);
}

test "text_pymupdf: a line per line, no separator between blocks, on the repository fixtures" {
    var ctx = try Context.init();
    defer ctx.deinit();

    var doc = try Document.open(&ctx, "tests/fixtures/text_sample.pdf");
    defer doc.deinit();
    // PyMuPDF: doc[0].get_text()
    try expectPage(&doc, 0, TextOptions.pymupdf, "Hello World\n" ++
        "This is a test document for zig-mupdf.\n" ++
        "It contains multiple lines of text.\n" ++
        "Search term: zigmupdf\n");

    var columns = try Document.open(&ctx, corpus_dir ++ "/columns.pdf");
    defer columns.deinit();
    const text = try pymupdfText(&columns, 0, TextOptions.pymupdf);
    defer testing.allocator.free(text);
    // PyMuPDF: doc[0].get_text()[:126]. The paragraph wraps: every line ends
    // with a newline and the heading block is not followed by a blank line.
    try testing.expect(std.mem.startsWith(u8, text, "Two columns under one heading\n" ++
        "Lorem ipsum dolor sit amet, consectetur\n" ++
        "adipiscing elit, sed do eiusmod tempor incididunt\n"));
    try testing.expect(std.mem.indexOf(u8, text, "\n\n") == null);
}

test "getText keeps MuPDF's layout" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, corpus_dir ++ "/columns.pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    const text = try page.getText(testing.allocator);
    defer testing.allocator.free(text);
    // The wrapped lines of a block are joined with a space.
    try testing.expect(std.mem.startsWith(u8, text, "Two columns under one heading\n" ++
        "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore"));

    // `.text` is still `getText`.
    const as_text = try page.getTextAs(.text, testing.allocator, .{});
    defer testing.allocator.free(as_text);
    try testing.expectEqualStrings(text, as_text);
}

test "text_pymupdf: a page without text gives an empty string" {
    var ctx = try Context.init();
    defer ctx.deinit();

    var doc = try Document.createPdf(&ctx);
    defer doc.deinit();
    try doc.newPage(-1, 595, 842);
    const blank = try pymupdfText(&doc, 0, TextOptions.pymupdf);
    defer testing.allocator.free(blank);
    try testing.expectEqual(@as(usize, 0), blank.len);

    // empty.pdf: blank page, drawings only, image only, spaces only, text
    // off the page, empty content stream, 1x1 page, one character.
    // PyMuPDF: [p.get_text() for p in doc]
    var empty = try Document.open(&ctx, corpus_dir ++ "/empty.pdf");
    defer empty.deinit();
    const expected = [_][]const u8{ "", "", "", "     \n", "", "", "", "x\n" };
    for (expected, 0..) |want, n| try expectPage(&empty, n, TextOptions.pymupdf, want);
}

test "TextPage.exportAs(.text_pymupdf) is PyMuPDF TextPage.extractText()" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, corpus_dir ++ "/paragraphs.pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();

    const golden = try loadGolden("paragraphs");
    defer golden.deinit();

    // One text page serves several outputs, as with PyMuPDF's `textpage=`.
    var text_page = try page.extractText(TextOptions.pymupdf);
    defer text_page.deinit();
    const text = try text_page.exportAs(.text_pymupdf, testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(golden.value.text.default[0], text);

    // Its lines are those of the blocks. (PyMuPDF: "".join(b[4] for b in
    // page.get_text("blocks")) == page.get_text() on this page.)
    var blocks = try text_page.getBlocks(testing.allocator);
    defer blocks.deinit();
    var joined = std.ArrayListUnmanaged(u8){};
    defer joined.deinit(testing.allocator);
    for (blocks.blocks) |block| try joined.appendSlice(testing.allocator, block.text);
    try testing.expectEqualStrings(text, joined.items);
}

test "TextOptions.ignore_rotation extracts in unrotated coordinates without touching the document" {
    var ctx = try Context.init();
    defer ctx.deinit();
    // Page 0 has /Rotate 90.
    var doc = try Document.open(&ctx, corpus_dir ++ "/rotated.pdf");
    defer doc.deinit();
    var page = try doc.loadPage(0);
    defer page.deinit();
    try testing.expectEqual(@as(i32, 90), page.rotation());

    // PyMuPDF: page.get_text("words")[0] ==
    // (60.0, 42.88, 109.776, 64.912, 'Rotate', 0, 0, 0)
    var words = try page.getWords(testing.allocator, TextOptions.pymupdf);
    defer words.deinit();
    try testing.expectEqualStrings("Rotate", words.words[0].text);
    try testing.expectApproxEqAbs(@as(f32, 60.0), words.words[0].bbox.x0, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 42.88), words.words[0].bbox.y0, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 109.776), words.words[0].bbox.x1, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 64.912), words.words[0].bbox.y1, 0.01);

    // Without the option the word is where the rotated page shows it.
    var rotated = TextOptions.pymupdf;
    rotated.ignore_rotation = false;
    var rotated_words = try page.getWords(testing.allocator, rotated);
    defer rotated_words.deinit();
    try testing.expectEqualStrings("Rotate", rotated_words.words[0].text);
    try testing.expect(@abs(rotated_words.words[0].bbox.x0 - 60.0) > 100);

    // The page is still rotated and the document has no pending changes.
    try testing.expectEqual(@as(i32, 90), page.rotation());
    try testing.expectEqual(@as(c_int, 0), c.c.pdf_has_unsaved_changes(ctx.ptr, doc.asPdf().?));
    const bounds = try page.bounds();
    try testing.expectApproxEqAbs(@as(f32, 842), bounds.x1 - bounds.x0, 0.01);
}

test "TextOptions.cid_for_unknown_unicode gives the character code instead of U+FFFD" {
    var ctx = try Context.init();
    defer ctx.deinit();
    // The page ends with three lines in a Type 3 font that has no Unicode
    // for its character codes 0, 1 and 2, followed by "last line".
    var doc = try Document.open(&ctx, corpus_dir ++ "/special_chars.pdf");
    defer doc.deinit();

    // PyMuPDF: doc[0].get_text()[-20:]. Code 0 becomes U+0000, and PyMuPDF
    // does not end a line whose last character is U+0000.
    const with = try pymupdfText(&doc, 0, TextOptions.pymupdf);
    defer testing.allocator.free(with);
    try testing.expect(std.mem.endsWith(u8, with, "\x01\x02\x00\x00\x01\n\x00last line\n"));

    // PyMuPDF: doc[0].get_text(flags=TEXTFLAGS_TEXT & ~TEXT_CID_FOR_UNKNOWN_UNICODE)[-20:]
    var options = TextOptions.pymupdf;
    options.cid_for_unknown_unicode = false;
    const without = try pymupdfText(&doc, 0, options);
    defer testing.allocator.free(without);
    try testing.expect(std.mem.endsWith(u8, without, "\u{FFFD}\u{FFFD}\u{FFFD}\n\u{FFFD}\u{FFFD}\n\u{FFFD}\nlast line\n"));
}

test "text_pymupdf works on non-PDF documents" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, "tests/fixtures/formats/sample.svg");
    defer doc.deinit();
    // PyMuPDF: pymupdf.open("sample.svg")[0].get_text()
    try expectPage(&doc, 0, TextOptions.pymupdf, "Hello SVG\n");
}

// ============================================================================
// Differences from PyMuPDF that depend on how MuPDF is built
// (docs/FEATURE_PARITY.md, "Known differences"). With the build option on,
// the corpus test above requires these documents to match like any other;
// with it off, the tests below pin what comes out instead.
// ============================================================================

test "CJK text in fonts that are not embedded: needs -Dcjk-fonts" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, corpus_dir ++ "/cjk_not_embedded.pdf");
    defer doc.deinit();
    const golden = try loadGolden("cjk_not_embedded");
    defer golden.deinit();

    const text = try pymupdfText(&doc, 0, TextOptions.pymupdf);
    defer testing.allocator.free(text);
    const latin = "Latin text in Helvetica on the same page\n";
    const expected = golden.value.text.default[0];
    // PyMuPDF decodes the CJK lines with its bundled Droid Sans Fallback.
    try testing.expect(std.mem.startsWith(u8, expected, latin ++ "简体中文 china-s 非嵌入\n"));
    if (build_options.cjk_fonts) {
        try testing.expectEqualStrings(expected, text);
    } else {
        // No CJK font to stand in: MuPDF falls back to a Latin font and the
        // two-byte codes come out as single bytes.
        try testing.expect(std.mem.startsWith(u8, text, latin));
        try testing.expect(std.mem.indexOf(u8, text, "简体中文") == null);
    }
}

test "fields without an appearance stream that need rich text layout: needs -Dhtml" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, corpus_dir ++ "/rich_text_no_appearance.pdf");
    defer doc.deinit();
    const golden = try loadGolden("rich_text_no_appearance");
    defer golden.deinit();

    const text = try pymupdfText(&doc, 0, TextOptions.pymupdf);
    defer testing.allocator.free(text);
    const shared = "Page text above the fields\nFree text with a default style\n";
    const expected = golden.value.text.default[0];
    // PyMuPDF lays out the field's rich value (/RV) with MuPDF's HTML engine.
    try testing.expectEqualStrings(shared ++ "Rich value line one\nand line two\n", expected);
    if (build_options.html) {
        try testing.expectEqualStrings(expected, text);
    } else {
        // Without that engine the field shows its plain value.
        try testing.expect(std.mem.startsWith(u8, text, shared));
        try testing.expect(std.mem.indexOf(u8, text, "Rich value") == null);
    }
}
