# Migrating from PyMuPDF to zig-mupdf

Side-by-side recipes for the things PyMuPDF scripts do most. For the full
list of what exists and what does not, see [FEATURE_PARITY.md](FEATURE_PARITY.md).

Every Zig snippet below is compiled by `zig build test`
(`scripts/check_migration_guide.py` copies them into
`src/migration_guide_test.zig`). Unless a snippet declares them itself, it
assumes these are in scope:

```text
const std = @import("std");
const mupdf = @import("mupdf");

var ctx: mupdf.Context          // try mupdf.Context.init()
var doc: mupdf.Document         // an open PDF
var page: mupdf.Page            // a page of doc
const allocator: std.mem.Allocator
```

## What changes in general

| | PyMuPDF | zig-mupdf |
|---|---|---|
| Global state | hidden, one per process | explicit `Context`; one per thread |
| Lifetime | garbage collected | `defer x.deinit()` on every context, document, page, pixmap, text page |
| Returned strings and lists | Python objects | allocated with the allocator you pass; you free them |
| Errors | exceptions | Zig errors (`mupdf.Error`), handled with `try` / `catch` |
| Page numbers | 0-based, except 1-based in TOC lists | 0-based everywhere |
| Negative indices (`doc[-1]`) | allowed | not allowed; use `pageCount() - 1` |
| Names | `snake_case` | `camelCase` methods, options in structs |
| Coordinates | top-left origin, points | the same |
| Threads | not thread-safe | `Context.initThreadSafe()` and one `clone()` per thread |

Order of cleanup matters: release pages before their document and documents
before their context. `defer` does this for you if you declare them in that
order.

## Open, inspect, close

```python
import pymupdf

doc = pymupdf.open("in.pdf")
if doc.needs_pass:
    doc.authenticate("secret")
print(doc.page_count, doc.metadata["title"])
page = doc[0]
print(page.rect.width, page.rect.height, page.rotation)
doc.close()
```

```zig
var ctx = try mupdf.Context.init();
defer ctx.deinit();

var doc = try mupdf.Document.open(&ctx, "in.pdf");
defer doc.deinit();
if (try doc.needsPassword()) {
    if (!try doc.authenticate("secret")) return error.WrongPassword;
}

const title = try doc.getMetadata(.title, allocator);
defer if (title) |t| allocator.free(t);
std.debug.print("{d} pages, title {s}\n", .{ try doc.pageCount(), title orelse "" });

var page = try doc.loadPage(0);
defer page.deinit();
std.debug.print("{d} x {d}, rotated {d}\n", .{ try page.width(), try page.height(), page.rotation() });
```

Opening from bytes (`pymupdf.open(stream=data, filetype="pdf")`):

```zig
const data = try std.fs.cwd().readFileAlloc(allocator, "in.pdf", 256 << 20);
defer allocator.free(data); // must outlive the document
var from_memory = try mupdf.Document.openFromMemory(&ctx, data, "application/pdf");
defer from_memory.deinit();
```

## PDF-only uploads

```python
doc = pymupdf.open("pdf", data)            # or: pymupdf.open(stream=data, filetype="pdf")
```

This does **not** limit PyMuPDF to PDFs. `filetype` is a hint: MuPDF asks every
format handler to recognise the content first, and any match outranks the
declared type. With PyMuPDF 2.2 (MuPDF 1.28.6), `open("pdf", data)` on the
files in `tests/fixtures/formats` gives:

| Bytes | `open("pdf", data)` | `doc.is_pdf` | `doc.metadata["format"]` |
|-------|---------------------|--------------|--------------------------|
| PDF | opens | `True` | `PDF 1.4` |
| XPS | opens | `False` | `XPS` |
| SVG | opens | `False` | `SVG` |
| EPUB | opens | `False` | `EPUB` |
| FB2 | opens | `False` | `FictionBook2` |
| HTML | opens | `False` | `HTML5` |
| DOCX | opens | `False` | `Office document` |
| CBZ | opens | `False` | `zip` |
| PNG | opens | `False` | `Image` |
| plain text | `FileDataError` | | |

(`scripts/repro/pymupdf_filetype_check.py` prints this table.) A service that
means to accept PDFs therefore also runs MuPDF's XPS, SVG, HTML/EPUB, Office
and image code on whatever is uploaded, unless it checks `doc.is_pdf` after
opening, and by then the file has been parsed.

`Document.openFromMemory(&ctx, data, "application/pdf")` behaves the same way,
for the same reason. To open PDFs only:

```zig
const data = try std.fs.cwd().readFileAlloc(allocator, "upload.bin", 256 << 20);
defer allocator.free(data); // borrowed by the document: freed after it

var doc = try mupdf.Document.openPdfFromMemory(&ctx, data); // error.OpenFailed unless it is a PDF
defer doc.deinit();
```

Only MuPDF's PDF parser sees the bytes; it still repairs damaged PDFs as
usual. `openFromMemoryWith(&ctx, data, .{ .magic = ".xps", .strict_format = true })`
does the same for any other declared type, `batch.Options.strict_format` for
batches, and the example server has `--pdf-only`.

## Time limits

PyMuPDF has no way to interrupt a call: a page that takes for ever takes the
thread (and, under the GIL, the interpreter's other threads' turn) with it,
and the usual workaround is a process per document that can be killed.

```zig
var token = mupdf.CancelToken{};
ctx.setCancelToken(&token);
defer ctx.setCancelToken(null);

var watchdog = mupdf.Watchdog{}; // one thread for any number of tokens
try watchdog.start();
defer watchdog.stop();

watchdog.arm(&token, 5 * std.time.ns_per_s);
defer watchdog.disarm(&token);
const text = page.getText(allocator) catch |err| switch (err) {
    error.Timeout => return, // nothing leaked; page, doc and ctx are still usable after token.reset()
    else => return err,
};
defer allocator.free(text);
```

`token.cancel()` from another thread does the same with `error.Aborted`. This
is MuPDF's `fz_cookie`, so it stops MuPDF between the operations of a page and
not inside one; [PROCESSING_LIMITS.md](PROCESSING_LIMITS.md) says what that
does and does not cover.

## Extract text

### Plain text

```python
text = page.get_text()  # same as page.get_text("text")
```

```zig
const text = try page.getTextAs(.text_pymupdf, allocator, mupdf.TextOptions.pymupdf);
defer allocator.free(text);
```

This returns the bytes of PyMuPDF's string encoded as UTF-8: every line ends
with `\n`, nothing else separates blocks, and a page without text gives an
empty string. The two halves each do one part of the job:

- `.text_pymupdf` lays the text out as PyMuPDF's `TextPage.extractText()`;
- `TextOptions.pymupdf` extracts it the way PyMuPDF's `get_text()` does by
  default: clipped to the visible page, including the text of form fields and
  annotations, with character codes for characters that have no Unicode
  mapping, and with a rotated page read as if it were not rotated. Pass it
  to `getWords`, `getBlocks` and the other calls that take options as well.

Other flags map to fields of `TextOptions`:

```python
text = page.get_text("text", flags=pymupdf.TEXTFLAGS_TEXT | pymupdf.TEXT_DEHYPHENATE)
```

```zig
var options = mupdf.TextOptions.pymupdf;
options.dehyphenate = true;
const joined = try page.getTextAs(.text_pymupdf, allocator, options);
defer allocator.free(joined);
```

To get several outputs from one extraction, as with PyMuPDF's `textpage=`
argument, build the text page once:

```zig
var text_page = try page.extractText(mupdf.TextOptions.pymupdf);
defer text_page.deinit();
const plain = try text_page.exportAs(.text_pymupdf, allocator); // TextPage.extractText()
defer allocator.free(plain);
var words = try text_page.getWords(allocator); // TextPage.extractWORDS()
defer words.deinit();
```

The output is compared with PyMuPDF page by page by
`scripts/text_parity.py`; the feature parity matrix
[lists what was compared](FEATURE_PARITY.md#plain-text-parity-with-pymupdf)
and the two cases that differ (CJK fonts that are not embedded, and fields
without an appearance stream that need rich text layout).

`page.getText(allocator)` is a different, shorter layout: MuPDF's own
flattening, which joins the lines of a block with a space and writes one
`\n` per block, from the page contents only (no annotations, no clipping).
Use it when you want paragraphs rather than PyMuPDF's lines:

```zig
const paragraphs = try page.getText(allocator);
defer allocator.free(paragraphs);
```

### Words

```python
for x0, y0, x1, y1, word, block_no, line_no, word_no in page.get_text("words"):
    ...
```

```zig
var words = try page.getWords(allocator, .{});
defer words.deinit();
for (words.words) |w| {
    std.debug.print("{s} at ({d}, {d}) block {d} line {d} word {d}\n", .{
        w.text, w.bbox.x0, w.bbox.y0, w.block_no, w.line_no, w.word_no,
    });
}
```

### Blocks

```python
for x0, y0, x1, y1, text, block_no, block_type in page.get_text("blocks"):
    ...
```

```zig
var blocks = try page.getBlocks(allocator, .{ .preserve_images = true });
defer blocks.deinit();
for (blocks.blocks) |b| {
    if (b.block_type == .text) std.debug.print("{d}: {s}", .{ b.block_no, b.text });
}
```

Without `.preserve_images` only text blocks are returned, which is also
PyMuPDF's default for `"blocks"`.

### Fonts, sizes and colours (`"dict"` / `"rawdict"`)

```python
for block in page.get_text("dict")["blocks"]:
    for line in block.get("lines", []):
        for span in line["spans"]:
            print(span["font"], span["size"], span["color"], span["text"])
```

```zig
var text_page = try page.extractText(.{});
defer text_page.deinit();

var block_iter = text_page.blocks();
while (block_iter.next()) |block| {
    var line_iter = block.lines();
    while (line_iter.next()) |line| {
        var span_iter = line.spans();
        while (span_iter.next()) |span| {
            const span_text = try span.getText(allocator);
            defer allocator.free(span_text);
            std.debug.print("{s} {d}pt #{x:0>6} bold={} {s}\n", .{
                span.font.name(), span.size, span.color, span.isBold(), span_text,
            });
            // "rawdict": the characters of the span with their boxes
            var chars = span.chars();
            while (chars.next()) |ch| _ = ch.quad.toRect();
        }
    }
}
```

`span.flags` uses PyMuPDF's bit values (`mupdf.SpanFlags.bold` is 16,
`italic` 2, `serif` 4, `monospaced` 8, `superscript` 1).

If you hand the result to something that already consumes PyMuPDF's JSON,
`getTextAs(.json, ...)` and `getTextAs(.rawjson, ...)` produce the same keys
and nesting:

```zig
const json = try page.getTextAs(.json, allocator, .{});
defer allocator.free(json);
```

HTML, XHTML and XML work the same way with `.html`, `.xhtml`, `.xml`.

### Text in a rectangle

```python
text = page.get_textbox(rect)
words = page.get_text("words", clip=rect)
```

```zig
const area = mupdf.Rect{ .x0 = 72, .y0 = 50, .x1 = 300, .y1 = 80 };
const boxed = try page.getTextbox(area, allocator);
defer allocator.free(boxed);

var clipped_words = try page.getWords(allocator, .{ .clip = area });
defer clipped_words.deinit();
```

### Search

```python
for rect in page.search_for("invoice"):
    ...
```

```zig
const hits = try page.search("invoice", allocator);
defer allocator.free(hits);
for (hits) |hit| {
    const r = hit.quad.toRect();
    std.debug.print("found at {d},{d}\n", .{ r.x0, r.y0 });
}
```

## Render pages

```python
pix = page.get_pixmap(dpi=150)
pix.save("page.png")

pix = page.get_pixmap(matrix=pymupdf.Matrix(2, 2), colorspace=pymupdf.csGRAY,
                      clip=rect, alpha=False, annots=False)
jpeg_bytes = pix.tobytes("jpeg", jpg_quality=85)
```

```zig
var pix = try page.render(.{ .dpi = 150 });
defer pix.deinit();
try pix.savePng("page.png");

var gray = try page.render(.{
    .matrix = mupdf.Matrix.scale(2, 2),
    .colorspace = .gray,
    .clip = .{ .x0 = 0, .y0 = 0, .x1 = 300, .y1 = 200 },
    .alpha = false,
    .annots = false,
});
defer gray.deinit();
const jpeg_bytes = try gray.toJpeg(allocator, 85);
defer allocator.free(jpeg_bytes);
```

Raw pixels are in `pix.samples()` (`pix.stride()` bytes per row,
`pix.components()` bytes per pixel), like `pix.samples` in PyMuPDF. JPEG has
no alpha channel, so `toJpeg` refuses pixmaps rendered with `.alpha = true`;
use `toPng`.

## Extract images

The stored image files, as PyMuPDF's `extract_image` returns them:

```python
for img in page.get_images(full=True):
    xref, smask, width, height, bpc, cs, alt_cs, name, filt, referencer = img
    info = doc.extract_image(xref)
    upload(f"img-{xref}.{info['ext']}", info["image"])
```

```zig
const images = try page.getImages(allocator);
defer allocator.free(images);
for (images) |info| {
    var img = try doc.extractImage(allocator, info.xref);
    defer img.deinit(allocator);

    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "img-{d}.{s}", .{ info.xref, img.ext });
    try std.fs.cwd().writeFile(.{ .sub_path = name, .data = img.image });
}
```

`getImages` returns the same entries as `get_images(full=True)`, in the same
order and with the same duplicates (an image drawn under two names, or from a
Form XObject, is listed each time). The tuple fields map to `ImageInfo` as
`xref`, `smask`, `width`, `height`, `bpc`, `colorspace`, `alt_colorspace`,
`ref_name` (PyMuPDF `name`), `filter` and `referencer`; without `full=True`
PyMuPDF just drops `referencer`. The strings are borrowed from the document,
so copy them if you need them after `doc.deinit()`. Inline images are not
listed (PyMuPDF does not list them either), and an image dictionary written
directly into the resources has `xref` 0, which `extractImage` rejects like
PyMuPDF does.

`extractImage` returns the same bytes as `extract_image(xref)["image"]`:

| Stored as | `ext` | `image` |
|---|---|---|
| `DCTDecode` (gray / RGB) | `jpeg` | the stored stream, unchanged |
| `DCTDecode` CMYK | `jpeg` | re-encoded JPEG (inverted CMYK, quality 95) |
| `JPXDecode` | `jpx` | the stored stream, unchanged |
| anything else (`FlateDecode`, `LZWDecode`, `RunLengthDecode`, `CCITTFaxDecode`, `JBIG2Decode`, unfiltered, ...) | `png` | PNG encoded by MuPDF |

The other `extract_image` keys are fields: `width`, `height`, `colorspace`
(component count), `bpc`, `xres`, `yres`, `smask`, `cs_name` (`cs-name`) and
`size()`. A bad xref or an object that is not an image gives
`error.InvalidArgument` (PyMuPDF's `ValueError`). Like PyMuPDF, the image's
`/SMask` is not applied; extract `img.smask` separately if you need it.

To work with decoded pixels instead (PyMuPDF `Pixmap(doc, xref)`):

```python
pix = pymupdf.Pixmap(doc, xref)
pix.save(f"img-{xref}.png")
```

```zig
const xref = 12; // from getImages
var image = try page.loadImage(xref);
defer image.deinit();
var image_pix = try image.toPixmap();
defer image_pix.deinit();
try image_pix.savePng("img.png");
```

## Image positions and counts

```python
n = len(page.get_image_info())                # images drawn on the page
for info in page.get_image_info(xrefs=True):
    print(info["bbox"], info["width"], info["height"], info["xref"])
```

```zig
const n = try page.countImages(); // same number, no text page built

var drawn = try page.getImageInfo(allocator, .{ .xrefs = true });
defer drawn.deinit();
for (drawn.items) |info| {
    std.debug.print("{any} {d}x{d} xref={d}\n", .{ info.bbox, info.width, info.height, info.xref });
}
_ = n;
```

Both count draws, not image objects, exactly like PyMuPDF: an image drawn
twice is two entries, and inline images, images inside form XObjects and
annotation appearances, and shadings are included; draws with fill alpha below
0.5 are not. `bbox` and `transform` are in unrotated page coordinates, as in
PyMuPDF.

## Merge, split and reorder

```python
out = pymupdf.open()
out.insert_pdf(a)                                   # all of a
out.insert_pdf(b, from_page=2, to_page=4)           # pages 3-5 of b
out.insert_pdf(b, from_page=0, to_page=0, start_at=0, rotate=90)
out.save("merged.pdf", garbage=3, deflate=True)
```

```zig
var a = try mupdf.Document.open(&ctx, "a.pdf");
defer a.deinit();
var b = try mupdf.Document.open(&ctx, "b.pdf");
defer b.deinit();

var out = try mupdf.Document.createPdf(&ctx);
defer out.deinit();
_ = try out.insertPdf(&a, .{});
_ = try out.insertPdf(&b, .{ .from_page = 2, .to_page = 4 });
_ = try out.insertPdf(&b, .{ .from_page = 0, .to_page = 0, .start_at = 0, .rotate = 90 });
try out.save("merged.pdf", .{ .garbage = 3 });
```

`insertPdf` copies page content, annotations and external links. Form
fields, links between pages and the source's bookmarks are not carried over.

Page-level editing:

| PyMuPDF | zig-mupdf |
|---|---|
| `doc.new_page(width=595, height=842)` | `try doc.newPage(-1, 595, 842)` |
| `doc.delete_page(3)` | `try doc.deletePage(3)` |
| `doc.delete_pages(2, 5)` (inclusive) | `try doc.deletePageRange(2, 6)` (end exclusive) |
| `doc.select([0, 2, 4])` | `try doc.rearrangePages(&.{ 0, 2, 4 })` |
| `doc.copy_page(0)` | `try doc.copyPage(0, -1)` |
| `doc.move_page(5, 0)` | `try doc.movePage(5, 0)` |
| `page.set_rotation(90)` | `try page.setRotation(90)` |

Splitting a document into single pages:

```zig
const count = try doc.pageCount();
var n: i32 = 0;
while (n < count) : (n += 1) {
    var single = try mupdf.Document.createPdf(&ctx);
    defer single.deinit();
    _ = try single.insertPdf(&doc, .{ .from_page = n, .to_page = n });

    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "page-{d}.pdf", .{n + 1});
    try single.save(path, .{ .garbage = 3 });
}
```

## Save, compress, encrypt

```python
doc.save("out.pdf", garbage=4, deflate=True, clean=True)
data = doc.tobytes()
doc.save("locked.pdf", encryption=pymupdf.PDF_ENCRYPT_AES_256,
         owner_pw="owner", user_pw="user",
         permissions=pymupdf.PDF_PERM_PRINT | pymupdf.PDF_PERM_ACCESSIBILITY)
```

```zig
try doc.save("out.pdf", .{ .garbage = 4, .clean = true });

const bytes = try doc.saveToMemory(allocator, .{});
defer allocator.free(bytes);

var perms = mupdf.Permissions.none;
perms.print = true;
perms.accessibility = true;
try doc.save("locked.pdf", .{
    .encryption = .aes_256,
    .owner_password = "owner",
    .user_password = "user",
    .permissions = perms,
});
```

| PyMuPDF `save()` argument | `SaveOptions` field |
|---|---|
| `garbage=0..4` | `.garbage` |
| `deflate=True` | `.compress = 1` (the default; `0` turns it off) |
| `deflate_images`, `deflate_fonts` | `.compress_images`, `.compress_fonts` (default true) |
| `clean=True` | `.clean` (and `.sanitize`) |
| `linear=True` | `.linearize` |
| `pretty=True`, `ascii=True` | `.pretty`, `.ascii` |
| `expand=255` | `.decompress` |
| `use_objstms=1` | `.use_objstms` |
| `incremental=True` | `.incremental`, or `doc.saveIncremental(path)` |
| `encryption=`, `owner_pw=`, `user_pw=`, `permissions=` | `.encryption`, `.owner_password`, `.user_password`, `.permissions` |
| `preserve_metadata` | `.preserve_metadata` |

To remove a password: authenticate, then save with `.encryption = .none`.
`doc.permissions` becomes `try doc.permissions()`, a struct of bools
(`.print`, `.copy`, `.modify`, ...).

## Bookmarks (table of contents)

```python
toc = doc.get_toc()              # [[level, title, page], ...]  page is 1-based
doc.set_toc([[1, "Intro", 1], [2, "Scope", 2], [1, "Appendix", 9]])
```

```zig
if (doc.loadOutline()) |loaded| {
    var outline = loaded;
    defer outline.deinit();
    const entries = try outline.toList(allocator);
    defer allocator.free(entries);
    for (entries) |e| {
        // e.depth is 0-based (PyMuPDF level - 1), e.item.page is 0-based
        std.debug.print("{d} {s} -> page {d}\n", .{ e.depth, e.item.title, e.item.page });
    }
}

try doc.setToc(&.{
    .{ .level = 1, .title = "Intro", .page = 0 },
    .{ .level = 2, .title = "Scope", .page = 1 },
    .{ .level = 1, .title = "Appendix", .page = 8 },
}, allocator);
```

Mind the off-by-one: PyMuPDF TOC pages are 1-based, `TocEntry.page` is
0-based like every other page number. `setToc(&.{}, allocator)` removes the
outline.

## Annotations and highlights

```python
for quad in page.search_for("important", quads=True):
    annot = page.add_highlight_annot(quad)
    annot.set_colors(stroke=(1, 1, 0))
    annot.set_info(content="check this")
    annot.update()
```

```zig
const found = try page.search("important", allocator);
defer allocator.free(found);
for (found) |hit| {
    var annot = try page.createAnnotation(.highlight);
    annot.setQuadPoints(&.{hit.quad});
    annot.setColor(.{ .r = 1, .g = 1, .b = 0 });
    annot.setContents("check this");
    annot.update();
}

if (page.getAnnotations()) |existing| {
    var annots = existing;
    while (annots.next()) |annot| {
        std.debug.print("{s}: {s}\n", .{ @tagName(annot.getType()), annot.getContents() });
    }
}
```

## Redaction

```python
for rect in page.search_for("555-0142"):
    page.add_redact_annot(rect)
page.apply_redactions()
doc.save("redacted.pdf", garbage=3, deflate=True)
```

```zig
const secrets = try page.search("555-0142", allocator);
defer allocator.free(secrets);
for (secrets) |hit| {
    var redaction = try page.createAnnotation(.redact);
    redaction.setRect(hit.quad.toRect());
    redaction.update();
}
_ = try page.applyRedactions(.{});
try doc.save("redacted.pdf", .{ .garbage = 3 });
```

`applyRedactions` removes the covered text, image pixels and line art from
the page content, not just from view. Save with `.garbage` so the old
content streams are dropped from the file. Do not save incrementally: an
incremental save keeps the previous revision, including what you redacted.

The options map to PyMuPDF's arguments: `.images` (`none`, `remove`,
`pixels`, `remove_unless_invisible`), `.line_art` (`none`,
`remove_if_covered`, `remove_if_touched`), `.text` (`remove`, `none`,
`remove_invisible`).

## Fill forms

```python
for widget in page.widgets():
    if widget.field_name == "name":
        widget.field_value = "Ada Lovelace"
    elif widget.field_name == "subscribe":
        widget.field_value = True
    elif widget.field_name == "country":
        widget.field_value = "Japan"
    widget.update()
doc.save("filled.pdf")
```

```zig
if (page.getWidgets()) |all| {
    var widgets = all;
    while (widgets.next()) |found_widget| {
        var widget = found_widget;
        const field = try widget.getName(allocator);
        defer allocator.free(field);

        if (std.mem.eql(u8, field, "name")) {
            try widget.setTextValue("Ada Lovelace");
        } else if (std.mem.eql(u8, field, "subscribe")) {
            try widget.setChecked(true);
        } else if (std.mem.eql(u8, field, "country")) {
            try widget.setChoiceValue("Japan");
        }
    }
}
try doc.save("filled.pdf", .{});
```

The setters regenerate the field's appearance, so there is no separate
`update()` step. `widget.setValue(text)` picks the right setter from the
field type if you have all values as strings. Read-only fields and type
mismatches return `error.InvalidArgument`.

Reading works as before: `widget.getType()`, `getValue()`, `isChecked()`,
`getChoiceOptions(allocator)`, `getMaxLen()`, `isReadOnly()`.

JavaScript is not compiled in, so calculated fields are not recalculated and
format/validation scripts do not run.

## Multi-threading

PyMuPDF has to be driven from one thread at a time. Here each thread works
on its own clone of a lock-enabled context:

```zig
var base = try mupdf.Context.initThreadSafe();
defer base.deinit(); // after every clone is gone

var worker_ctx = try base.clone(); // one per thread
defer worker_ctx.deinit();
var worker_doc = try mupdf.Document.open(&worker_ctx, "in.pdf");
defer worker_doc.deinit();
```

A document and everything loaded from it belongs to the context that opened
it; do not pass pages between threads.

## Does a page have vector graphics?

```python
has_vectors = bool(page.get_drawings())
n_paths = len(page.get_drawings())
```

```zig
const has_vectors = try page.hasDrawings();
const n_paths = try page.countDrawings();
std.debug.print("vectors: {}, paths: {d}\n", .{ has_vectors, n_paths });
```

Both give the same answer as PyMuPDF on every page, because they count the
same things: filled and stroked paths in the page contents, form XObjects,
tiling patterns, soft masks, annotations and widgets. A path still counts
when it is invisible, zero-size, off the page or clipped away. Clip paths,
text (Type 3 glyphs included), images and shadings do not count, and neither
does content in a hidden layer or a hidden annotation. `hasDrawings` stops
reading the page at the first path and allocates nothing for it, so use it
when you only need `bool(...)`. The path details (`items`, colours, `rect`,
`extended=True` clips and groups) are not available.

## Not available yet

If your script depends on one of these, it cannot be ported today:

- drawing onto pages: `insert_text`, `insert_textbox`, `insert_image`,
  `insert_htmlbox`, `draw_*`, `Shape`, `TextWriter`, `show_pdf_page`
- `Story`, `doc.layout()` and `convert_to_pdf` (EPUB, MOBI, FB2, HTML, TXT
  and Office files open and extract like in PyMuPDF, at PyMuPDF's default
  page size, but cannot be laid out at another size)
- `find_tables`; the path details of `get_drawings` (only `bool()` and `len()`
  have equivalents, see above)
- OCR
- `xref_*` object access, embedded files, layers (OCGs), page labels
- creating links and form fields (`insert_link`, `add_widget`)

[FEATURE_PARITY.md](FEATURE_PARITY.md) has the complete list.
