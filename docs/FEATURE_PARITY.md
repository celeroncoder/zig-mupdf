# Feature parity: zig-mupdf vs PyMuPDF

What a PyMuPDF user gets, and does not get, when moving to zig-mupdf.

- Reference: PyMuPDF 2.2 (MuPDF 1.28.6), public API as listed by `dir()` on each class.
- zig-mupdf: this repository (vendored MuPDF 1.28.6, the same engine version).
- Migration recipes for everything marked SUPPORTED or PARTIAL are in
  [MIGRATION.md](MIGRATION.md).

Status meanings:

| Status | Meaning |
|---|---|
| **SUPPORTED** | Same capability, covered by a test. Naming and calling conventions differ (see the migration guide). |
| **PARTIAL** | The common case works; the note says what is missing. |
| **MISSING** | Not available. You can still reach MuPDF's C API through `mupdf.c`, but there is no safe wrapper. |

## Summary

<!-- counts generated from the tables below; rerun scripts/parity_counts.py after editing -->

| Area | Supported | Partial | Missing |
|---|---:|---:|---:|
| Opening, saving, security | 14 | 2 | 3 |
| Document structure and metadata | 6 | 2 | 13 |
| Page tree editing | 9 | 1 | 1 |
| Page geometry | 4 | 1 | 4 |
| Rendering and pixmaps | 14 | 2 | 8 |
| Text extraction and search | 15 | 3 | 7 |
| Images | 5 | 0 | 5 |
| Links | 1 | 1 | 4 |
| Annotations | 8 | 3 | 7 |
| Redaction | 2 | 0 | 0 |
| Forms (widgets) | 9 | 2 | 4 |
| Content creation (drawing, inserting text) | 0 | 0 | 10 |
| Vector graphics and tables | 1 | 0 | 4 |
| Geometry helpers | 3 | 2 | 2 |
| Other | 2 | 1 | 6 |
| **Total** | **93** | **20** | **78** |

Reading and transforming existing PDFs (extract, render, search, merge,
split, encrypt, redact, annotate, fill forms, bookmarks) is covered.
Producing new page content (drawing text, images and vector graphics onto a
page) is the large area that is not.

## Gaps closed in this change

These were MISSING before and were picked because each one blocks a whole
class of PyMuPDF scripts rather than a single call:

| # | Gap | PyMuPDF | zig-mupdf |
|---|---|---|---|
| 1 | Text extraction modes | `get_text("words" / "blocks" / "dict" / "rawdict" / "json" / "html" / "xhtml" / "xml")`, `get_textbox`, `clip=`, span font and colour | `page.getWords`, `getBlocks`, `getTextAs`, `getTextbox`, `TextOptions.clip`, `TextLine.spans` |
| 2 | Render options | `get_pixmap(dpi=, colorspace=, alpha=, clip=, annots=)`, `pix.tobytes("jpeg")` | `page.render(RenderOptions)`, `pixmap.toJpeg`, `toPnm`, `convert` |
| 3 | Merging and page editing | `insert_pdf`, `new_page`, `copy_page`, `move_page`, `set_rotation` | `doc.insertPdf`, `newPage`, `copyPage`, `movePage`, `page.setRotation` |
| 4 | Save to memory, encryption | `tobytes()`, `save(encryption=, owner_pw=, user_pw=, permissions=)`, `doc.permissions` | `doc.saveToMemory`, `SaveOptions.encryption` etc., `doc.permissions` |
| 5 | Writing bookmarks | `set_toc` | `doc.setToc` |
| 6 | Redaction | `add_redact_annot` + `apply_redactions` | `createAnnotation(.redact)` + `page.applyRedactions` |
| 7 | Form filling | `widget.field_value = ...; widget.update()` | `widget.setValue`, `setTextValue`, `setChecked`, `setChoiceValue` |

## Biggest remaining gaps

Ranked by how often they stop a migration:

1. **Writing page content**: `insert_text`, `insert_textbox`, `insert_image`,
   `insert_htmlbox`, `draw_*`, `Shape`, `TextWriter`, `show_pdf_page`
   (watermarks, stamps, page numbers, N-up).
2. **Laying out reflowable documents**: EPUB, MOBI, FB2, HTML, TXT and Office
   files open and extract like in PyMuPDF, but only at PyMuPDF's default page
   size: there is no `doc.layout()`, `Story`, `insert_htmlbox` or
   `convert_to_pdf`.
3. **Tables and vector graphics**: `find_tables`, `get_drawings` path details
   (`page.hasDrawings` / `countDrawings` cover `bool()` / `len()`).
4. **OCR**: `get_textpage_ocr`, `pdfocr_save` (Tesseract is not bundled).
5. **Low-level object access**: `xref_object`, `xref_stream`, `update_object`,
   `xref_get_key` / `xref_set_key`. PyMuPDF scripts use these as an escape hatch.
6. **Creating links and form fields**: `insert_link`, `add_widget`.
7. **Embedded files, optional content (layers), page labels, journalling.**

## Detailed matrix

`-` in the zig-mupdf column means there is no equivalent.

### Opening, saving, security

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `pymupdf.open(path)` | `Document.open(&ctx, path)` | SUPPORTED | An explicit `Context` is required. |
| `pymupdf.open(stream=, filetype=)` | `Document.openFromMemory(&ctx, data, magic)` | SUPPORTED | The data must outlive the document. As in PyMuPDF, the type is a hint: the content decides which format is opened. `Document.openPdfFromMemory` / `OpenOptions.strict_format` open with the declared parser only, which PyMuPDF cannot do ([PROCESSING_LIMITS.md](PROCESSING_LIMITS.md)). |
| `pymupdf.open()` (new empty PDF) | `Document.createPdf(&ctx)` | SUPPORTED | |
| Input formats: PDF, XPS, SVG, CBZ, images | same | SUPPORTED | See README "Supported formats". |
| Input formats: EPUB, MOBI, FB2, HTML/XHTML, TXT, Office | same | SUPPORTED | Needs the HTML engine (`-Dhtml`, on by default, see [BUILD_OPTIONS.md](BUILD_OPTIONS.md)). Laid out at 400 x 600 pt with 11 pt text like PyMuPDF, so pages and text match; text in scripts that need the Noto fonts (Arabic, Hebrew, Devanagari, ...) wraps differently. Markdown is not built. |
| `doc.close()` | `doc.deinit()` | SUPPORTED | |
| `doc.needs_pass`, `doc.authenticate(pw)` | `doc.needsPassword()`, `doc.authenticate(pw)` | PARTIAL | `authenticate` returns a bool, not PyMuPDF's 1/2/4/6 code saying whether the user or owner password matched. `needsPassword()` stays true after `authenticate`, like `needs_pass`, but it is safe to call at any time: PyMuPDF's `needs_pass` after `authenticate` retries the empty password and breaks decryption. A failed `authenticate` after a successful one keeps the document unlocked. |
| `doc.is_encrypted` | `doc.isEncrypted()` | SUPPORTED | Same meaning: true while the document still needs a password, false after `authenticate`. `doc.hasEncryption()` tells whether the file is encrypted at all (even with an empty user password). |
| `doc.permissions` | `doc.permissions()` | SUPPORTED | Returns a struct of bools; `Permissions.toBits()` gives the PyMuPDF integer's permission bits. |
| `doc.save(path, garbage=, deflate=, clean=, linear=, pretty=, ascii=, expand=, use_objstms=, ...)` | `doc.save(path, SaveOptions)` | SUPPORTED | |
| `doc.save(encryption=, owner_pw=, user_pw=, permissions=)` | `SaveOptions.encryption`, `.owner_password`, `.user_password`, `.permissions` | SUPPORTED | RC4-40/128, AES-128/256, decrypt with `.none`. |
| `doc.saveIncr()` | `doc.saveIncremental(path)` | SUPPORTED | |
| `doc.can_save_incrementally()` | `doc.canSaveIncrementally()` | SUPPORTED | |
| `doc.tobytes()` / `doc.write()` | `doc.saveToMemory(allocator, SaveOptions)` | SUPPORTED | |
| `doc.ez_save()` | `doc.save(path, .{ .garbage = 3 })` | SUPPORTED | Streams are compressed by default. |
| `doc.is_pdf`, `doc.is_form_pdf` | `doc.isPdf()`, `doc.isFormPdf()` | PARTIAL | `isFormPdf` is a bool, not the field count. `is_repaired`, `is_dirty`, `is_fast_webaccess` are missing. |
| `doc.convert_to_pdf()` | - | MISSING | |
| `doc.scrub()` | - | MISSING | Redaction and `setMetadata` cover parts of it by hand. |
| `doc.journal_*` (undo/redo) | - | MISSING | |

### Document structure and metadata

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `doc.page_count`, `len(doc)` | `doc.pageCount()` | SUPPORTED | Returns an error for broken page trees instead of raising later. |
| `doc[n]`, `doc.load_page(n)` | `doc.loadPage(n)` | PARTIAL | No negative indices; call `page.deinit()` when done. |
| `for page in doc` / `doc.pages()` | loop over `0..pageCount()` | SUPPORTED | |
| `doc.metadata` | `doc.getAllMetadata(allocator)`, `doc.getMetadata(key, allocator)` | SUPPORTED | |
| `doc.set_metadata({...})` | `doc.setMetadata(key, value)` | SUPPORTED | One key per call. |
| `doc.get_toc()` | `doc.loadOutline()` then `outline.toList(allocator)` | PARTIAL | Gives title, depth, page, URI; `simple=False` details (zoom, colour, bold/italic) are missing. Depth is 0-based, pages are 0-based. |
| `doc.set_toc(toc)` | `doc.setToc(entries, allocator)` | SUPPORTED | Levels 1-based, pages 0-based. Destinations are page tops; no per-entry colour/style/zoom. |
| `doc.outline` (linked `Outline` objects) | `outline.toList(allocator)` | SUPPORTED | A flat list with depth instead of linked nodes. |
| `doc.set_toc_item`, `doc.del_toc_item` | - | MISSING | Rewrite the whole list with `setToc`. |
| `doc.get_xml_metadata()`, `set_xml_metadata`, `del_xml_metadata` | - | MISSING | |
| `doc.get_page_labels()`, `set_page_labels`, `page.get_label()` | - | MISSING | |
| `doc.pagelayout`, `pagemode`, `set_pagelayout`, `set_pagemode` | - | MISSING | |
| `doc.language`, `set_language`, `markinfo` | - | MISSING | |
| `doc.embfile_*` (attachments) | - | MISSING | |
| `doc.get_ocgs()`, `add_ocg`, `set_layer`, `layer_ui_configs` (optional content) | - | MISSING | |
| `doc.xref_object`, `xref_stream`, `xref_get_key`, `xref_set_key`, `update_object`, `update_stream`, `xref_length` | - | MISSING | Use `mupdf.c` with care: raw calls can `longjmp`. |
| `doc.pdf_catalog()`, `pdf_trailer()` | - | MISSING | |
| `doc.extract_font()`, `get_page_fonts()`, `subset_fonts()` | - | MISSING | Font names of extracted text are available per span. |
| `doc.resolve_link()`, `resolve_names()` | - | MISSING | |
| `doc.get_sigflags()` | - | MISSING | Signature widgets are reported as `WidgetType.signature`. |
| `doc.chapter_count`, locations (EPUB) | - | MISSING | No reflowable formats. |

### Page tree editing

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `doc.new_page(pno, width, height)` | `doc.newPage(at, width, height)` | SUPPORTED | Does not return the page; load it afterwards. |
| `doc.insert_page(pno, text=...)` | `doc.newPage` | PARTIAL | Blank page only; no initial text. |
| `doc.delete_page(n)` | `doc.deletePage(n)` | SUPPORTED | |
| `doc.delete_pages(from, to)` | `doc.deletePageRange(start, end)` | SUPPORTED | `end` is exclusive. |
| `doc.select([..])` | `doc.rearrangePages(order)` | SUPPORTED | |
| `doc.copy_page(pno, to)` | `doc.copyPage(page_num, to)` | SUPPORTED | Shares content with the original, like PyMuPDF. |
| `doc.fullcopy_page(pno, to)` | - | MISSING | |
| `doc.move_page(pno, to)` | `doc.movePage(page_num, to)` | SUPPORTED | |
| `doc.insert_pdf(src, from_page, to_page, start_at, rotate, annots)` | `doc.insertPdf(&src, InsertPdfOptions)` | SUPPORTED | Not carried over: form fields, internal links, bookmarks (`links=`, `widgets=`, `join_duplicates=`, `final=` options). |
| `doc.insert_file(path)` | `Document.open` + `insertPdf` | SUPPORTED | PDF sources only. |
| single page from another PDF | `doc.insertPageFrom(to, &src, from)` | SUPPORTED | |

### Page geometry

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.rect`, `page.bound()` | `page.bounds()`, `page.width()`, `page.height()` | SUPPORTED | |
| `page.rotation` | `page.rotation()` | SUPPORTED | |
| `page.set_rotation(deg)` | `page.setRotation(deg)` | SUPPORTED | |
| `page.number`, `page.parent` | `page.doc` | PARTIAL | The page does not remember its number. |
| `page.mediabox`, `cropbox`, `artbox`, `bleedbox`, `trimbox` | - | MISSING | `bounds()` is the cropbox-based visible area. |
| `page.set_mediabox`, `set_cropbox`, ... | - | MISSING | |
| `page.rotation_matrix`, `derotation_matrix`, `transformation_matrix` | - | MISSING | Build them with `Matrix`. |
| `page.remove_rotation()` | - | MISSING | |
| `Matrix(zoom_x, zoom_y)`, `prerotate`, `concat`, `invert` | `Matrix.scale`, `rotate`, `translate`, `shear`, `concat`, `invert`, `preScale`, ... | SUPPORTED | |

### Rendering and pixmaps

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.get_pixmap()` | `page.render(.{})` or `page.toPixmap(scale, rotation)` | SUPPORTED | |
| `get_pixmap(matrix=)` | `RenderOptions.matrix` | SUPPORTED | |
| `get_pixmap(dpi=)` | `RenderOptions.dpi` | SUPPORTED | Also recorded in the pixmap, as in PyMuPDF. |
| `get_pixmap(colorspace=csGRAY/csRGB/csCMYK)` | `RenderOptions.colorspace` | SUPPORTED | |
| `get_pixmap(alpha=True)` | `RenderOptions.alpha` | SUPPORTED | |
| `get_pixmap(clip=)` | `RenderOptions.clip` | SUPPORTED | |
| `get_pixmap(annots=False)` | `RenderOptions.annots` | SUPPORTED | |
| `pix.width`, `height`, `n`, `stride`, `samples`, `alpha`, `xres`, `yres` | `width()`, `height()`, `components()`, `stride()`, `samples()`, `alpha()`, `resolution()` | SUPPORTED | |
| `pix.save("x.png")`, `pix.tobytes("png")` | `pix.savePng(path)`, `pix.toPng(allocator)` | SUPPORTED | |
| `pix.tobytes("jpeg", jpg_quality=)` | `pix.toJpeg(allocator, quality)` | SUPPORTED | |
| `pix.tobytes("pnm")` / `"pgm"` / `"ppm"` | `pix.toPnm(allocator)` | SUPPORTED | |
| `pix.save()` to PAM, PSD, PBM, PS; `pil_save` | - | MISSING | |
| `Pixmap(colorspace, pix)` (convert) | `pix.convert(colorspace, keep_alpha)` | SUPPORTED | |
| `pix.set_dpi()` | `pix.setResolution(x, y)` | SUPPORTED | |
| `Pixmap(doc, xref)`, `Pixmap(path)` | `page.loadImage(xref)` + `image.toPixmap()` | PARTIAL | From an embedded image only, not from an image file. |
| `pix.pixel(x, y)`, `set_pixel`, `set_rect`, `clear_with` | `samples()` | PARTIAL | Read or write the sample buffer directly. |
| `pix.tint_with`, `gamma_with`, `invert_irect`, `shrink`, `warp`, `copy`, `set_alpha` | - | MISSING | |
| `pix.color_count`, `color_topusage`, `is_monochrome`, `is_unicolor`, `digest` | - | MISSING | |
| `page.get_svg_image()` | - | MISSING | |
| `page.get_displaylist()`, `DisplayList` | - | MISSING | |
| `doc.get_page_pixmap(pno)` | `loadPage` + `render` | SUPPORTED | |
| `get_pixmap` of an annotation (`annot.get_pixmap()`) | - | MISSING | |
| OCR output (`pdfocr_save`, `pdfocr_tobytes`) | - | MISSING | |
| Rendering with a cookie / progress / abort | - | MISSING | |

### Text extraction and search

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.get_text()` / `get_text("text")` | `page.getTextAs(.text_pymupdf, allocator, TextOptions.pymupdf)` | SUPPORTED | The same bytes as PyMuPDF's string encoded as UTF-8, see [Plain text parity with PyMuPDF](#plain-text-parity-with-pymupdf) for how this is checked and the two known differences. `page.getText(allocator)` is MuPDF's own layout instead: the lines of a block joined with a space, and one `\n` per block. |
| `page.get_text("words")` | `page.getWords(allocator, options)` | SUPPORTED | Same boxes and block/line/word numbers as PyMuPDF on the test fixtures. |
| `page.get_text("blocks")` | `page.getBlocks(allocator, options)` | SUPPORTED | Image blocks need `.preserve_images = true`. |
| `page.get_text("dict")` | `page.extractText` then `blocks()` / `lines()` / `spans()` | SUPPORTED | Typed iteration instead of a dict. |
| `page.get_text("rawdict")` | `span.chars()` | SUPPORTED | |
| `page.get_text("json")` / `"rawjson"` | `page.getTextAs(.json / .rawjson, ...)` | PARTIAL | Same keys and nesting; compact output, and image blocks carry geometry but not the image bytes. |
| `page.get_text("html")` | `page.getTextAs(.html, ...)` | PARTIAL | MuPDF's HTML; images are not embedded as PyMuPDF does. |
| `page.get_text("xhtml")`, `"xml"` | `page.getTextAs(.xhtml / .xml, ...)` | SUPPORTED | |
| `get_text(clip=rect)` | `TextOptions.clip` | SUPPORTED | |
| `page.get_textbox(rect)` | `page.getTextbox(rect, allocator)` | SUPPORTED | |
| `get_text(flags=TEXT_PRESERVE_LIGATURES / WHITESPACE / IMAGES / INHIBIT_SPACES / DEHYPHENATE / PRESERVE_SPANS / MEDIABOX_CLIP / CID_FOR_UNKNOWN_UNICODE / ACCURATE_BBOXES / IGNORE_ACTUALTEXT)` | fields of `TextOptions` | SUPPORTED | `TextOptions.pymupdf` reproduces PyMuPDF's defaults (`TEXTFLAGS_TEXT`: ligatures and whitespace preserved, clipped to the page, character codes for unmapped characters, no dehyphenation). |
| Rotated pages extracted in unrotated coordinates (PyMuPDF sets `/Rotate` to 0 while it builds a text page) | `TextOptions.ignore_rotation` | SUPPORTED | Set by `TextOptions.pymupdf`. Unlike PyMuPDF, the document is not modified. |
| Text of form fields and annotations included | `TextOptions.annots` | SUPPORTED | Off by default here, always on in PyMuPDF. |
| `get_text(sort=True)` | - | MISSING | Sort the words or blocks yourself by `bbox`. |
| `get_text(delimiters=, tolerance=)` for words | - | MISSING | |
| span `font`, `size`, `color`, `flags` (bold, italic, serif, mono, superscript), `origin`, `bbox`, `ascender`, `descender` | `Span` fields, `Font` | SUPPORTED | Ascender/descender are in the JSON output only. |
| `page.get_textpage()`, `TextPage.extract*` | `page.extractText(options)`, `TextPage.getText`, `getWords`, `getBlocks`, `exportAs`, `getTextbox` | SUPPORTED | Reuse one `TextPage` for several outputs, as with PyMuPDF. `TextPage.extractText()` is `exportAs(.text_pymupdf, ...)`. |
| `page.search_for(needle)` | `page.search(needle, allocator)` | PARTIAL | Returns quads (`hit.quad.toRect()` for rectangles); at most 512 hits per page; no `clip=` or `quads=` switch. |
| `doc.search_page_for(pno, needle)` | `loadPage` + `search` | SUPPORTED | |
| `doc.get_page_text(pno)` | `loadPage` + `getTextAs(.text_pymupdf, ...)` | SUPPORTED | |
| `page.get_text_selection`, `extractSelection` | - | MISSING | |
| `page.get_texttrace()`, `get_bboxlog()` | - | MISSING | |
| `page.get_textpage_ocr()` | - | MISSING | No OCR. |
| `page.get_fonts()` | - | MISSING | |
| `pymupdf4llm.to_markdown`, `page.get_text("markdown")`-style layout output | - | MISSING | Build it from blocks and spans. |

#### Plain text parity with PyMuPDF

`page.getTextAs(.text_pymupdf, allocator, TextOptions.pymupdf)` is meant to
return exactly `page.get_text("text").encode("utf-8")`. It follows PyMuPDF's
`TextPage.extractText()` and `Page.get_textpage()`:

- every line ends with `\n`; nothing else separates blocks, so there are no
  blank lines between paragraphs; a page without text gives an empty string;
- a line is not ended a second time if its last character already is `\n`,
  nor if its last character is U+0000;
- ligatures (`ﬁ`) and whitespace characters are kept as they are in the file
  and hyphenated words are not joined, unless the matching `TextOptions`
  field is changed. With `dehyphenate` the hyphen is dropped and the line
  runs on into the next one, as in PyMuPDF;
- text outside the visible page is dropped, the text of annotations and form
  fields is included, and a rotated page is read as if it were not rotated;
- a character without a Unicode mapping is output as its character code,
  and a lone surrogate or a value beyond U+10FFFF as U+FFFD.

`scripts/text_parity.py check` compares the two page by page, with the
default flags, with `TEXT_DEHYPHENATE`, and with `TEXT_PRESERVE_LIGATURES`
and `TEXT_PRESERVE_WHITESPACE` turned off. With PyMuPDF 2.2 every page is
byte-identical in all three settings on:

- `tests/fixtures/*.pdf` and `examples/example.pdf` (111 pages);
- the generated corpus in `tests/fixtures/pymupdf_text` (67 pages:
  multi-column text, wrapped and justified paragraphs, hyphenation,
  ligatures, odd whitespace and spacing, rotated pages and rotated text,
  empty pages, Cyrillic, Greek, Hebrew, Arabic, CJK, Hangul, Devanagari, Thai
  and non-BMP characters, vertical writing, annotations and form fields, text
  on the page edges, unmapped and unusual characters, CJK fonts that are
  not embedded, rich text form fields), which `zig build test` checks
  against PyMuPDF's stored output;
- the 165 PDFs of PyMuPDF's own test suite (1441 pages);
- reflowable documents: `tests/fixtures/pymupdf_text/reflowable` (HTML, EPUB,
  FB2 and TXT with wrapped paragraphs, 7 pages, checked by `zig build test`)
  and the 18 EPUB, MOBI, FB2, HTML, XHTML, TXT, DOCX and HWPX files of
  PyMuPDF's test suite (639 pages).

That holds for the default build. Two build options, both on by default,
are needed for it ([BUILD_OPTIONS.md](BUILD_OPTIONS.md) has what they cost).
With an option off, one difference appears; it then affects `getText` and
the other text calls in the same way, and a test in
`src/pymupdf_text_test.zig` pins it:

1. **`-Dcjk-fonts=false`: CJK text in fonts that are not embedded.** PyMuPDF
   bundles a CJK fallback font (Droid Sans Fallback). Without it, a CJK font
   that is neither embedded nor replaceable fails to load, MuPDF substitutes
   a Latin font, and the two-byte character codes come out as single bytes:
   the text of such a font is wrong, not just differently laid out. CJK text
   in embedded fonts is identical.
   (`tests/fixtures/pymupdf_text/cjk_not_embedded.pdf`)
2. **`-Dhtml=false`: form fields and free-text annotations that have no
   appearance stream and need rich text layout** (a `/RV` rich value, a `/DS`
   default style, or text outside the base-14 encodings). MuPDF builds the
   missing appearance with its HTML engine; without it the plain value is
   drawn instead, or nothing at all. Fields and annotations that carry an
   appearance stream, which is the normal case, are identical. One page of
   PyMuPDF's test suite (`test-2333.pdf`) is of this kind.
   (`tests/fixtures/pymupdf_text/rich_text_no_appearance.pdf`)

One difference remains in every build: PyMuPDF also bundles the Noto fonts
for other scripts (14 MB), this build does not. In a reflowable document,
text in a script that Charis SIL and Droid Sans Fallback do not cover
(Arabic, Hebrew, Devanagari, ...) has the same characters as in PyMuPDF but
its lines break at different places. No PDF in the comparison was affected.

Not text differences, but worth knowing:

- PyMuPDF refuses to open a PDF whose page count is invalid; zig-mupdf opens
  it with zero pages. Neither returns any text.
- The comparison ran on x86-64 Linux against the PyMuPDF wheel. Both sides
  use the same MuPDF version, but they are compiled differently (this build
  targets the host CPU and may fuse multiply-adds), so coordinates can differ
  in the last bit. No page in the comparison was affected by this.

### Images

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.get_images(full=True)` | `page.getImages(allocator)` | SUPPORTED | Every `full=True` field (xref, smask, width, height, bpc, colorspace, alt. colorspace, name, filter, referencer), no cap on the count, same order and duplicates as PyMuPDF (Form XObjects included). Names are raw bytes. |
| `doc.extract_image(xref)` | `doc.extractImage(allocator, xref)` | SUPPORTED | Same bytes and keys as PyMuPDF: stored JPEG / JPX streams unchanged, CMYK JPEG re-encoded, everything else as MuPDF's PNG. Checked byte for byte against PyMuPDF with `scripts/image_parity.py`. |
| `Pixmap(doc, xref)` | `page.loadImage(xref).toPixmap()` | SUPPORTED | |
| image position via `get_text("dict")` image blocks | `TextBlock.image_transform`, `bbox` with `.preserve_images` | SUPPORTED | |
| `page.get_image_info(hashes, xrefs)`, `len(page.get_image_info())` | `page.getImageInfo(allocator, .{ .hashes, .xrefs })`, `page.countImages()` | SUPPORTED | Same entries, order and fields (bbox, transform, width, height, colorspace, cs-name, xres, yres, bpc, size, has-mask, digest, xref), checked against PyMuPDF by `scripts/compare_image_info.py`. `countImages` skips the text page and shading rasterisation. An image that fails to decode gets no digest instead of raising. |
| `page.get_image_rects()`, `get_image_bbox()` | - | MISSING | Filter `getImageInfo(.{ .xrefs = true })` by `xref`. |
| `page.insert_image()` | - | MISSING | |
| `page.replace_image()`, `delete_image()` | - | MISSING | |
| `doc.rewrite_images()` (recompress) | - | MISSING | |
| `doc.get_page_xobjects()` | - | MISSING | |

### Links

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.get_links()` / `page.links()` | `page.loadLinks()` + `iterator()` | PARTIAL | Gives `rect` and `uri` (internal targets as `#page=N...` URIs); no parsed `kind`, `page`, `to`, `zoom`. |
| `page.first_link`, `link.next` | `LinkIterator.next()` | SUPPORTED | |
| `page.insert_link()` | - | MISSING | |
| `page.update_link()` | - | MISSING | |
| `page.delete_link()` | - | MISSING | |
| `link.set_border`, `set_colors`, `set_flags` | - | MISSING | |

### Annotations

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.annots()` | `page.getAnnotations()` + `next()` | SUPPORTED | No `types=` filter; check `getType()`. |
| `page.add_text_annot`, `add_freetext_annot`, `add_rect_annot`, `add_circle_annot`, `add_caret_annot`, ... | `page.createAnnotation(type)` + setters | PARTIAL | Every annotation type can be created; one generic constructor instead of one per type, so type-specific arguments (free-text font, icon) are not settable. |
| `page.add_highlight_annot(quads)`, `add_underline_annot`, `add_strikeout_annot`, `add_squiggly_annot` | `createAnnotation(.highlight)` + `setQuadPoints` | SUPPORTED | |
| `page.add_redact_annot(rect)` | `createAnnotation(.redact)` + `setRect` | SUPPORTED | No replacement text or fill colour. |
| `page.delete_annot(annot)` | `annot.delete()` | SUPPORTED | |
| `annot.type` | `annot.getType()` | SUPPORTED | |
| `annot.rect`, `set_rect` | `getRect()`, `setRect()` | SUPPORTED | |
| `annot.info` (content, title), `set_info` | `getContents`, `setContents`, `getAuthor`, `setAuthor` | PARTIAL | Subject, dates and id are missing. |
| `annot.colors`, `set_colors` | `getColor`, `setColor` | PARTIAL | Stroke colour only; no fill colour. |
| `annot.opacity`, `set_opacity` | `getOpacity`, `setOpacity` | SUPPORTED | |
| `annot.update()` | `annot.update()` | SUPPORTED | No `fontsize=`, `rotate=`, ... overrides. |
| `annot.vertices`, `add_line_annot(p1, p2)`, `add_polygon_annot`, `add_polyline_annot`, `add_ink_annot` | - | MISSING | The annotations can be created but their points cannot be set. |
| `annot.border`, `set_border`, `line_ends`, `set_line_ends` | - | MISSING | |
| `annot.flags`, `set_flags` | - | MISSING | |
| `annot.popup_rect`, `set_popup`, `set_open`, `has_popup` | - | MISSING | |
| `add_file_annot`, `annot.get_file()`, `add_stamp_annot` | - | MISSING | |
| `annot.get_text()`, `get_textbox()` | - | MISSING | Extract with `TextOptions.annots` and a clip instead. |
| `annot.xref`, `set_name`, `irt_xref`, `set_oc`, `set_blendmode`, `set_rotation` | - | MISSING | |

### Redaction

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.apply_redactions()` | `page.applyRedactions(.{})` | SUPPORTED | Text, images and line art under the redaction are removed from the content stream. |
| `apply_redactions(images=, graphics=, text=)` | `RedactOptions.images`, `.line_art`, `.text`, `.black_boxes` | SUPPORTED | |

### Forms (widgets)

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.widgets()` | `page.getWidgets()` + `next()` | SUPPORTED | No `types=` filter. |
| `widget.field_type` | `widget.getType()` | SUPPORTED | |
| `widget.field_name` | `widget.getName(allocator)` | SUPPORTED | Fully qualified name. |
| `widget.field_label` | `widget.getLabel()` | SUPPORTED | |
| `widget.field_value` (read) | `widget.getValue()`, `isChecked()` | SUPPORTED | |
| `widget.field_value = ...; widget.update()` | `widget.setValue(text)` or `setTextValue`, `setChecked`, `setChoiceValue` | SUPPORTED | The setters regenerate the appearance. List boxes store the value but, as in PyMuPDF, may render blank. |
| `widget.field_flags`, `text_maxlen`, `rect` | `getFlags()`, `isReadOnly()`, `getMaxLen()`, `getRect()` | SUPPORTED | |
| `widget.choice_values` | `widget.getChoiceOptions(allocator)` | SUPPORTED | |
| `widget.update()` | `widget.update()` | SUPPORTED | |
| `doc.is_form_pdf` | `doc.isFormPdf()` | PARTIAL | Bool, not the number of fields. |
| `widget.on_state()`, `button_states()` | `isChecked()` | PARTIAL | The on-state name is not exposed. |
| `page.add_widget()` (create fields) | - | MISSING | |
| `page.delete_widget()` | - | MISSING | |
| `widget.reset()`, `doc.need_appearances()`, `doc.bake()` (flatten) | - | MISSING | |
| Field scripts (`script_calc`, ...), JavaScript | - | MISSING | JavaScript is compiled out, so calculated fields are not recalculated. |

### Content creation (drawing, inserting text)

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `page.insert_text()` | - | MISSING | |
| `page.insert_textbox()` | - | MISSING | |
| `page.insert_htmlbox()` | - | MISSING | |
| `page.insert_font()`, `Font` (metrics, glyph lookup) | - | MISSING | |
| `page.draw_line`, `draw_rect`, `draw_circle`, `draw_bezier`, ... | - | MISSING | Square, circle and highlight annotations are a partial substitute for marking up a page. |
| `page.new_shape()`, `Shape` | - | MISSING | |
| `TextWriter` | - | MISSING | |
| `page.show_pdf_page()` (place a page onto another: N-up, watermark, overlay) | - | MISSING | |
| `Story`, `DocumentWriter`, `Archive` | - | MISSING | |
| `page.clean_contents()`, `wrap_contents()`, `get_contents()`, `read_contents()`, `set_contents()` | - | MISSING | `SaveOptions.clean` / `.sanitize` clean on save. |

### Vector graphics and tables

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `bool(page.get_drawings())`, `len(page.get_drawings())` | `page.hasDrawings()`, `page.countDrawings()` | SUPPORTED | Same result as PyMuPDF on every page of a 1,900-page corpus (`benchmarks/drawings_parity.py`). `hasDrawings` stops at the first path and allocates nothing for it: 0.01 ms vs 158 ms for `get_drawings()` on a 25,000-path page. |
| `page.get_drawings()` path details (`items`, colours, `rect`, ...), `extended=True`, `get_cdrawings()` | - | MISSING | Only presence and count are exposed. |
| `page.cluster_drawings()` | - | MISSING | |
| `page.find_tables()` | - | MISSING | |
| `page.recolor()`, `doc.recolor()` | - | MISSING | |

### Geometry helpers

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| `Rect(x0, y0, x1, y1)`, `width`, `height` | `Rect`, `width()`, `height()` | SUPPORTED | |
| `Rect` algebra: `intersect`, `include_rect`, `contains`, `transform`, `is_empty`, `+`, `*` | `Matrix.transformRect` | PARTIAL | Only transform; the rest is a few lines of arithmetic on the fields. |
| `Point`, `Quad`, `quad.rect` | `Point`, `Quad`, `quad.toRect()` | SUPPORTED | |
| `Point` / `Quad` algebra (`distance_to`, `transform`, `is_convex`) | `Matrix.transformPoint` | PARTIAL | |
| `Matrix` | `Matrix` | SUPPORTED | |
| `IRect` | - | MISSING | Pixmap sizes are plain integers. |
| `paper_size("a4")`, `paper_rect` | - | MISSING | A4 is 595 x 842, Letter is 612 x 792. |

### Other

| PyMuPDF | zig-mupdf | Status | Notes |
|---|---|---|---|
| Use from several threads | `Context.initThreadSafe()` + `clone()` per thread | SUPPORTED | PyMuPDF itself is not thread-safe; here each thread gets its own cloned context. |
| Errors | `mupdf.Error` error set | SUPPORTED | Every MuPDF exception is caught in the C shim and returned as a Zig error. |
| Warnings (`pymupdf.TOOLS.mupdf_warnings()`) | printed to stderr | PARTIAL | Not capturable. |
| `pymupdf.TOOLS` store and cache control | `Context.initWithOptions` (store size) | MISSING | No shrink/inspect calls. |
| `Colorspace` objects, ICC handling | `Colorspace` enum (gray, rgb, cmyk) | MISSING | No custom ICC colorspaces. |
| `pymupdf.Font`, `get_text_length()` | - | MISSING | |
| Command line module (`python -m pymupdf`) | `examples/pdf_info.zig`, HTTP server | MISSING | Different tools, not a port. |
| `doc.to_markdown()`, `to_text()`, `to_json()` (layout package) | - | MISSING | |
| Python niceties: context managers, slicing, `in`, `repr` | `defer x.deinit()` | MISSING | By design; see the migration guide. |
