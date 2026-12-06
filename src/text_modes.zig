//! PyMuPDF-style text extraction modes built on top of `TextPage`:
//! words, blocks, spans and the `dict` / `rawdict` JSON layouts.
//!
//! Everything here walks the structured text page that MuPDF already built,
//! so no call in this file can raise a MuPDF exception.

const std = @import("std");
const c = @import("c.zig");
const Error = @import("error.zig").Error;
const document = @import("document.zig");

const Rect = document.Rect;
const Point = document.Point;
const Font = document.Font;
const TextPage = document.TextPage;
const TextLine = document.TextLine;
const TextChar = document.TextChar;

const empty_rect = Rect{ .x0 = std.math.inf(f32), .y0 = std.math.inf(f32), .x1 = -std.math.inf(f32), .y1 = -std.math.inf(f32) };

fn isEmpty(r: Rect) bool {
    return !(r.x0 < r.x1 and r.y0 < r.y1);
}

fn unionRect(a: Rect, b: Rect) Rect {
    if (isEmpty(b)) return a;
    if (isEmpty(a)) return b;
    return .{
        .x0 = @min(a.x0, b.x0),
        .y0 = @min(a.y0, b.y0),
        .x1 = @max(a.x1, b.x1),
        .y1 = @max(a.y1, b.y1),
    };
}

fn appendCodepoint(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, cp: u21) Error!void {
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &utf8) catch blk: {
        // Lone surrogates and other unencodable values become U+FFFD.
        break :blk std.unicode.utf8Encode(0xFFFD, &utf8) catch unreachable;
    };
    buf.appendSlice(allocator, utf8[0..len]) catch return Error.OutOfMemory;
}

/// Whether a codepoint separates words (the rule of PyMuPDF's `extractWORDS`
/// with no extra delimiters: anything up to U+0020, plus the no-break space).
fn isWordDelimiter(cp: u21) bool {
    return cp <= 32 or cp == 160;
}

// ============================================================================
// Words
// ============================================================================

/// One word of a page, as in PyMuPDF's `page.get_text("words")` tuples
/// `(x0, y0, x1, y1, word, block_no, line_no, word_no)`.
pub const Word = struct {
    /// Bounding box of the word.
    bbox: Rect,
    /// The word (UTF-8), owned by the `WordList`.
    text: []const u8,
    /// Index of the block on the page (image blocks count too).
    block_no: u32,
    /// Index of the line within its block.
    line_no: u32,
    /// Index of the word within its line.
    word_no: u32,
};

/// Owned result of `Page.getWords` / `TextPage.getWords`.
pub const WordList = struct {
    words: []Word,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *WordList) void {
        self.arena.deinit();
        self.words = &.{};
    }
};

pub fn extractWords(text_page: *const TextPage, allocator: std.mem.Allocator) Error!WordList {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var words = std.ArrayListUnmanaged(Word){};
    var current = std.ArrayListUnmanaged(u8){};

    var block_no: u32 = 0;
    var block: ?*c.c.fz_stext_block = text_page.ptr.first_block;
    while (block) |b| : ({
        block = b.next;
        block_no += 1;
    }) {
        if (b.type != c.c.FZ_STEXT_BLOCK_TEXT) continue;
        var line_no: u32 = 0;
        var line: ?*c.c.fz_stext_line = b.u.t.first_line;
        while (line) |l| : ({
            line = l.next;
            line_no += 1;
        }) {
            var word_no: u32 = 0;
            var word_rect = empty_rect;
            var iter = lineChars(l);
            while (true) {
                const maybe_ch = iter.next();
                const at_break = if (maybe_ch) |ch| isWordDelimiter(ch.codepoint) else true;
                if (at_break) {
                    if (current.items.len > 0) {
                        const text = a.dupe(u8, current.items) catch return Error.OutOfMemory;
                        words.append(a, .{
                            .bbox = word_rect,
                            .text = text,
                            .block_no = block_no,
                            .line_no = line_no,
                            .word_no = word_no,
                        }) catch return Error.OutOfMemory;
                        word_no += 1;
                        current.clearRetainingCapacity();
                        word_rect = empty_rect;
                    }
                    if (maybe_ch == null) break;
                    continue;
                }
                const ch = maybe_ch.?;
                try appendCodepoint(&current, a, ch.codepoint);
                word_rect = unionRect(word_rect, ch.quad.toRect());
            }
        }
    }

    return .{
        .words = words.toOwnedSlice(a) catch return Error.OutOfMemory,
        .arena = arena,
    };
}

fn lineChars(line: *c.c.fz_stext_line) document.TextCharIterator {
    return .{ .current = line.first_char };
}

// ============================================================================
// Blocks
// ============================================================================

/// One block of a page, as in PyMuPDF's `page.get_text("blocks")` tuples
/// `(x0, y0, x1, y1, text, block_no, block_type)`.
pub const Block = struct {
    /// Bounding box of the block.
    bbox: Rect,
    /// For text blocks the lines of the block, each terminated by `\n`.
    /// For image blocks a description like
    /// `<image: DeviceRGB, width: 8, height: 8, bpc: 8>`.
    text: []const u8,
    /// Index of the block on the page.
    block_no: u32,
    block_type: document.BlockType,
};

/// Owned result of `Page.getBlocks` / `TextPage.getBlocks`.
pub const BlockList = struct {
    blocks: []Block,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *BlockList) void {
        self.arena.deinit();
        self.blocks = &.{};
    }
};

pub fn extractBlocks(text_page: *const TextPage, allocator: std.mem.Allocator) Error!BlockList {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var blocks = std.ArrayListUnmanaged(Block){};

    var block_no: u32 = 0;
    var block: ?*c.c.fz_stext_block = text_page.ptr.first_block;
    while (block) |b| : ({
        block = b.next;
        block_no += 1;
    }) {
        if (b.type == c.c.FZ_STEXT_BLOCK_TEXT) {
            var text = std.ArrayListUnmanaged(u8){};
            var block_rect = empty_rect;
            var last: u21 = 0;
            var line: ?*c.c.fz_stext_line = b.u.t.first_line;
            while (line) |l| : (line = l.next) {
                var line_rect = empty_rect;
                var iter = lineChars(l);
                while (iter.next()) |ch| {
                    try appendCodepoint(&text, a, ch.codepoint);
                    last = ch.codepoint;
                    line_rect = unionRect(line_rect, ch.quad.toRect());
                }
                if (last != '\n' and !isEmpty(line_rect)) {
                    text.append(a, '\n') catch return Error.OutOfMemory;
                }
                block_rect = unionRect(block_rect, line_rect);
            }
            if (isEmpty(block_rect)) continue;
            blocks.append(a, .{
                .bbox = block_rect,
                .text = text.toOwnedSlice(a) catch return Error.OutOfMemory,
                .block_no = block_no,
                .block_type = .text,
            }) catch return Error.OutOfMemory;
        } else if (b.type == c.c.FZ_STEXT_BLOCK_IMAGE) {
            const img = b.u.i.image;
            const bbox = Rect{ .x0 = b.bbox.x0, .y0 = b.bbox.y0, .x1 = b.bbox.x1, .y1 = b.bbox.y1 };
            if (isEmpty(bbox)) continue;
            const cs_name = c.c.mupdf_shim_image_colorspace_name(text_page.ctx_ptr, img);
            const text = std.fmt.allocPrint(a, "<image: {s}, width: {d}, height: {d}, bpc: {d}>", .{
                if (cs_name) |p| std.mem.span(p) else "",
                c.c.mupdf_shim_image_width(img),
                c.c.mupdf_shim_image_height(img),
                c.c.mupdf_shim_image_bpc(img),
            }) catch return Error.OutOfMemory;
            blocks.append(a, .{
                .bbox = bbox,
                .text = text,
                .block_no = block_no,
                .block_type = .image,
            }) catch return Error.OutOfMemory;
        }
    }

    return .{
        .blocks = blocks.toOwnedSlice(a) catch return Error.OutOfMemory,
        .arena = arena,
    };
}

// ============================================================================
// Plain text, PyMuPDF layout
// ============================================================================

/// Plain text of a text page laid out as PyMuPDF's `TextPage.extractText()`
/// (`page.get_text("text")`), encoded as UTF-8.
///
/// Every line ends with `\n`, unless it already ends with one or MuPDF
/// joined it to the next line (a hyphen removed by `dehyphenate`). Nothing is
/// written between blocks, and a page without text gives an empty string.
/// A character is kept only if its box, as PyMuPDF computes it, overlaps the
/// mediabox of the text page.
pub fn extractPyMuPdfText(text_page: *const TextPage, allocator: std.mem.Allocator) Error![]u8 {
    var buf = std.ArrayListUnmanaged(u8){};
    errdefer buf.deinit(allocator);
    try appendPyMuPdfText(&buf, allocator, text_page, text_page.ptr.first_block);
    return buf.toOwnedSlice(allocator) catch return Error.OutOfMemory;
}

fn appendPyMuPdfText(
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    text_page: *const TextPage,
    first_block: ?*c.c.fz_stext_block,
) Error!void {
    const ctx = text_page.ctx_ptr;
    const mediabox = text_page.ptr.mediabox;
    const keep_all = c.c.fz_is_infinite_rect(mediabox) != 0;

    var block = first_block;
    while (block) |b| : (block = b.next) {
        if (b.type == c.c.FZ_STEXT_BLOCK_STRUCT) {
            // Only present with structure collection; PyMuPDF descends too.
            if (b.u.s.down) |down| try appendPyMuPdfText(buf, allocator, text_page, down.*.first_block);
            continue;
        }
        if (b.type != c.c.FZ_STEXT_BLOCK_TEXT) continue;

        // The last character written for this block: 0 while there is none,
        // '\n' once the current line has been terminated.
        var last: c_int = 0;
        var line: ?*c.c.fz_stext_line = b.u.t.first_line;
        while (line) |l| : (line = l.next) {
            var break_line = true;
            var char: ?*c.c.fz_stext_char = l.first_char;
            while (char) |ch| : (char = ch.next) {
                if (ch.next == null and l.flags & c.c.FZ_STEXT_LINE_FLAGS_JOINED != 0) {
                    // The hyphen that dehyphenation removed: the line runs
                    // on into the next one.
                    break_line = false;
                    continue;
                }
                if (!keep_all) {
                    const box = c.c.mupdf_shim_pymupdf_char_bbox(ctx, l, ch);
                    const outside = mediabox.x0 >= box.x1 or mediabox.y0 >= box.y1 or
                        mediabox.x1 <= box.x0 or mediabox.y1 <= box.y0;
                    if (outside) continue;
                }
                last = ch.c;
                // PyMuPDF turns lone surrogates and values beyond U+10FFFF
                // into U+FFFD.
                try appendCodepoint(buf, allocator, if (ch.c >= 0 and ch.c <= 0x10FFFF) @intCast(ch.c) else 0xFFFD);
            }
            if (break_line and last != '\n' and last > 0) {
                buf.append(allocator, '\n') catch return Error.OutOfMemory;
                last = '\n';
            }
        }
        // A block whose last line was joined still ends its line.
        if (last != '\n' and last > 0) buf.append(allocator, '\n') catch return Error.OutOfMemory;
    }
}

// ============================================================================
// Spans
// ============================================================================

/// Font property bits of a span, with the values PyMuPDF uses for
/// `span["flags"]`.
pub const SpanFlags = struct {
    pub const superscript: u32 = 1;
    pub const italic: u32 = 2;
    pub const serif: u32 = 4;
    pub const monospaced: u32 = 8;
    pub const bold: u32 = 16;
};

/// A run of characters on one line that share font, size, colour and style
/// (a `span` of PyMuPDF's `page.get_text("dict")`).
pub const Span = struct {
    /// Font of the span.
    font: Font,
    /// Font size in points.
    size: f32,
    /// PyMuPDF-compatible font property bits, see `SpanFlags`.
    flags: u32,
    /// MuPDF character flags (`FZ_STEXT_*` style bits), PyMuPDF `char_flags`.
    char_flags: u16,
    /// Text colour as 0xRRGGBB.
    color: u32,
    /// Text opacity, 0-255.
    alpha: u8,
    /// Bidirectional level of the span.
    bidi: u16,
    /// Baseline origin of the first character.
    origin: Point,
    /// Bounding box of the span.
    bbox: Rect,
    /// Number of characters in the span.
    len: usize,
    first_char: ?*c.c.fz_stext_char,

    pub fn isBold(self: Span) bool {
        return self.flags & SpanFlags.bold != 0;
    }

    pub fn isItalic(self: Span) bool {
        return self.flags & SpanFlags.italic != 0;
    }

    /// Iterate over the characters of the span.
    pub fn chars(self: Span) SpanCharIterator {
        return .{ .inner = .{ .current = self.first_char }, .remaining = self.len };
    }

    /// The text of the span. The caller must free the returned slice.
    pub fn getText(self: Span, allocator: std.mem.Allocator) Error![]u8 {
        var buf = std.ArrayListUnmanaged(u8){};
        errdefer buf.deinit(allocator);
        var iter = self.chars();
        while (iter.next()) |ch| try appendCodepoint(&buf, allocator, ch.codepoint);
        return buf.toOwnedSlice(allocator) catch return Error.OutOfMemory;
    }
};

/// Iterator over the characters of one span.
pub const SpanCharIterator = struct {
    inner: document.TextCharIterator,
    remaining: usize,

    pub fn next(self: *SpanCharIterator) ?TextChar {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        return self.inner.next();
    }
};

fn spanFlags(ch: TextChar, superscript: bool) u32 {
    var flags: u32 = 0;
    if (superscript) flags |= SpanFlags.superscript;
    if (ch.font.isItalic()) flags |= SpanFlags.italic;
    if (ch.font.isSerif()) flags |= SpanFlags.serif;
    if (ch.font.isMonospaced()) flags |= SpanFlags.monospaced;
    if (ch.font.isBold() or ch.flags & c.c.FZ_STEXT_BOLD != 0) flags |= SpanFlags.bold;
    return flags;
}

fn sameStyle(a: TextChar, b: TextChar) bool {
    return a.font.ptr == b.font.ptr and a.size == b.size and a.flags == b.flags and
        a.argb == b.argb and a.bidi == b.bidi;
}

/// Baseline of a line, used to spot superscripts the way PyMuPDF does: on
/// ordinary horizontal lines, a character whose origin sits more than a
/// tenth of its size above the origin of the line's first character.
const Baseline = struct {
    horizontal: bool,
    y: f32,

    fn isSuperscript(self: Baseline, ch: TextChar) bool {
        return self.horizontal and ch.origin.y < self.y - ch.size * 0.1;
    }
};

/// Iterator over the spans of a line, see `TextLine.spans`.
pub const SpanIterator = struct {
    current: ?*c.c.fz_stext_char,
    baseline: Baseline,

    pub fn init(line: TextLine) SpanIterator {
        return .{
            .current = line.first_char,
            .baseline = .{
                .horizontal = line.wmode == 0 and line.dir.x == 1 and line.dir.y == 0,
                .y = if (line.first_char) |ch| ch.origin.y else 0,
            },
        };
    }

    pub fn next(self: *SpanIterator) ?Span {
        const first_ptr = self.current orelse return null;
        var iter = document.TextCharIterator{ .current = first_ptr };
        const first = iter.next().?;
        const superscript = self.baseline.isSuperscript(first);
        var bbox = first.quad.toRect();
        var len: usize = 1;
        while (iter.current != null) {
            var peek = iter;
            const ch = peek.next().?;
            if (!sameStyle(first, ch) or self.baseline.isSuperscript(ch) != superscript) break;
            bbox = unionRect(bbox, ch.quad.toRect());
            len += 1;
            iter = peek;
        }
        self.current = iter.current;
        return .{
            .font = first.font,
            .size = first.size,
            .flags = spanFlags(first, superscript),
            .char_flags = first.flags,
            .color = first.argb & 0xFFFFFF,
            .alpha = @intCast(first.argb >> 24),
            .bidi = first.bidi,
            .origin = first.origin,
            .bbox = bbox,
            .len = len,
            .first_char = first_ptr,
        };
    }
};

// ============================================================================
// dict / rawdict JSON
// ============================================================================

const JsonWriter = struct {
    buf: std.ArrayListUnmanaged(u8) = .{},
    allocator: std.mem.Allocator,

    fn raw(self: *JsonWriter, bytes: []const u8) Error!void {
        self.buf.appendSlice(self.allocator, bytes) catch return Error.OutOfMemory;
    }

    fn print(self: *JsonWriter, comptime fmt: []const u8, args: anytype) Error!void {
        var tmp: [128]u8 = undefined;
        const out = std.fmt.bufPrint(&tmp, fmt, args) catch return Error.OutOfMemory;
        try self.raw(out);
    }

    fn number(self: *JsonWriter, value: f32) Error!void {
        // JSON has no NaN/Infinity.
        if (!std.math.isFinite(value)) return self.raw("0");
        try self.print("{d}", .{value});
    }

    fn rect(self: *JsonWriter, r: Rect) Error!void {
        try self.raw("[");
        try self.number(r.x0);
        try self.raw(",");
        try self.number(r.y0);
        try self.raw(",");
        try self.number(r.x1);
        try self.raw(",");
        try self.number(r.y1);
        try self.raw("]");
    }

    fn point(self: *JsonWriter, p: Point) Error!void {
        try self.raw("[");
        try self.number(p.x);
        try self.raw(",");
        try self.number(p.y);
        try self.raw("]");
    }

    fn codepoint(self: *JsonWriter, cp: u21) Error!void {
        switch (cp) {
            '"' => try self.raw("\\\""),
            '\\' => try self.raw("\\\\"),
            '\n' => try self.raw("\\n"),
            '\r' => try self.raw("\\r"),
            '\t' => try self.raw("\\t"),
            else => {
                if (cp < 0x20 or cp == 0x7F) {
                    try self.print("\\u{x:0>4}", .{cp});
                } else {
                    try appendCodepoint(&self.buf, self.allocator, cp);
                }
            },
        }
    }

    fn string(self: *JsonWriter, s: []const u8) Error!void {
        try self.raw("\"");
        var view = std.unicode.Utf8View.initUnchecked(s).iterator();
        while (view.nextCodepoint()) |cp| try self.codepoint(cp);
        try self.raw("\"");
    }
};

/// Serialise a text page as JSON in the layout of PyMuPDF's
/// `page.get_text("json")` (`raw == false`) or `"rawjson"` (`raw == true`).
///
/// Differences from PyMuPDF: the output is compact (no indentation), numbers
/// use the shortest representation of the 32-bit value, and image blocks
/// carry their geometry and pixel format but not the image bytes.
pub fn writeDictJson(text_page: *const TextPage, allocator: std.mem.Allocator, raw: bool) Error![]u8 {
    var w = JsonWriter{ .allocator = allocator };
    errdefer w.buf.deinit(allocator);
    const ctx = text_page.ctx_ptr;

    const mediabox = text_page.mediabox();
    try w.raw("{\"width\":");
    try w.number(mediabox.x1 - mediabox.x0);
    try w.raw(",\"height\":");
    try w.number(mediabox.y1 - mediabox.y0);
    try w.raw(",\"blocks\":[");

    var block_no: u32 = 0;
    var block: ?*c.c.fz_stext_block = text_page.ptr.first_block;
    var first_block = true;
    while (block) |b| : ({
        block = b.next;
        block_no += 1;
    }) {
        const bbox = Rect{ .x0 = b.bbox.x0, .y0 = b.bbox.y0, .x1 = b.bbox.x1, .y1 = b.bbox.y1 };
        if (b.type == c.c.FZ_STEXT_BLOCK_IMAGE) {
            if (!first_block) try w.raw(",");
            first_block = false;
            const img = b.u.i.image;
            const t = b.u.i.transform;
            try w.print("{{\"type\":1,\"number\":{d},\"bbox\":", .{block_no});
            try w.rect(bbox);
            try w.print(",\"width\":{d},\"height\":{d},\"colorspace\":{d},\"xres\":{d},\"yres\":{d},\"bpc\":{d},\"transform\":[", .{
                c.c.mupdf_shim_image_width(img),
                c.c.mupdf_shim_image_height(img),
                c.c.mupdf_shim_image_n(img),
                c.c.mupdf_shim_image_xres(img),
                c.c.mupdf_shim_image_yres(img),
                c.c.mupdf_shim_image_bpc(img),
            });
            for ([_]f32{ t.a, t.b, t.c, t.d, t.e, t.f }, 0..) |v, i| {
                if (i > 0) try w.raw(",");
                try w.number(v);
            }
            try w.raw("]}");
            continue;
        }
        if (b.type != c.c.FZ_STEXT_BLOCK_TEXT) continue;

        if (!first_block) try w.raw(",");
        first_block = false;
        try w.print("{{\"type\":0,\"number\":{d},\"flags\":0,\"bbox\":", .{block_no});
        try w.rect(bbox);
        try w.raw(",\"lines\":[");

        var line: ?*c.c.fz_stext_line = b.u.t.first_line;
        var first_line = true;
        while (line) |l| : (line = l.next) {
            if (!first_line) try w.raw(",");
            first_line = false;
            try w.raw("{\"spans\":[");

            var spans = SpanIterator.init(.{
                .bbox = .{ .x0 = l.bbox.x0, .y0 = l.bbox.y0, .x1 = l.bbox.x1, .y1 = l.bbox.y1 },
                .wmode = l.wmode,
                .first_char = l.first_char,
                .dir = .{ .x = l.dir.x, .y = l.dir.y },
            });
            var first_span = true;
            while (spans.next()) |span| {
                if (!first_span) try w.raw(",");
                first_span = false;
                try w.raw("{\"size\":");
                try w.number(span.size);
                try w.print(",\"flags\":{d},\"bidi\":{d},\"char_flags\":{d},\"font\":", .{ span.flags, span.bidi, span.char_flags });
                try w.string(span.font.name());
                try w.print(",\"color\":{d},\"alpha\":{d},\"ascender\":", .{ span.color, span.alpha });
                try w.number(c.c.mupdf_shim_font_ascender(ctx, span.font.ptr));
                try w.raw(",\"descender\":");
                try w.number(c.c.mupdf_shim_font_descender(ctx, span.font.ptr));
                if (raw) {
                    try w.raw(",\"chars\":[");
                    var chars = span.chars();
                    var first_char = true;
                    while (chars.next()) |ch| {
                        if (!first_char) try w.raw(",");
                        first_char = false;
                        try w.raw("{\"origin\":");
                        try w.point(ch.origin);
                        try w.raw(",\"bbox\":");
                        try w.rect(ch.quad.toRect());
                        try w.raw(",\"c\":\"");
                        try w.codepoint(ch.codepoint);
                        // FZ_STEXT_SYNTHETIC: a character MuPDF made up (for
                        // example a space between words), not one in the file.
                        try w.raw(if (ch.flags & c.c.FZ_STEXT_SYNTHETIC != 0) "\",\"synthetic\":true}" else "\",\"synthetic\":false}");
                    }
                    try w.raw("]");
                } else {
                    try w.raw(",\"text\":\"");
                    var chars = span.chars();
                    while (chars.next()) |ch| try w.codepoint(ch.codepoint);
                    try w.raw("\"");
                }
                try w.raw(",\"origin\":");
                try w.point(span.origin);
                try w.raw(",\"bbox\":");
                try w.rect(span.bbox);
                try w.raw("}");
            }

            try w.print("],\"wmode\":{d},\"dir\":", .{l.wmode});
            try w.point(.{ .x = l.dir.x, .y = l.dir.y });
            try w.raw(",\"bbox\":");
            try w.rect(.{ .x0 = l.bbox.x0, .y0 = l.bbox.y0, .x1 = l.bbox.x1, .y1 = l.bbox.y1 });
            try w.raw("}");
        }
        try w.raw("]}");
    }
    try w.raw("]}");

    return w.buf.toOwnedSlice(allocator) catch return Error.OutOfMemory;
}
