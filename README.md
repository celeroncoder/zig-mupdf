# zig-mupdf

High-performance PDF processing library for Zig, wrapping the [MuPDF](https://mupdf.com/) C library. Faster than PyMuPDF with zero-cost abstractions and predictable memory management.

## Features

- **Document handling** -- open from file or memory, metadata read/write, save with options
- **Page rendering** -- render at any scale or DPI, gray/RGB/CMYK, alpha, clip; PNG, JPEG and PNM output
- **PDF editing** -- merge and split (`insertPdf`), blank pages, copy/move/delete/rotate pages, write bookmarks
- **Security** -- save with AES/RC4 encryption, passwords and permissions; true redaction
- **Annotations & forms** -- create and edit annotations, read and fill form fields
- **Text extraction** -- plain text (MuPDF's layout, or byte-identical to PyMuPDF's `get_text()`), words, blocks, spans (font, size, colour), JSON/HTML/XML, clip rectangles
- **Search** -- find text on pages with hit rectangles
- **Image extraction** -- enumerate and extract embedded images
- **Vector graphics check** -- `page.hasDrawings()` / `countDrawings()`, same answer as PyMuPDF's `bool(get_drawings())` / `len(...)`, with an early exit
- **Transformations** -- full `Matrix` API (scale, rotate, translate, concat)
- **Links & rotation** -- iterate page links, read page rotation
- **Parallel batch operations** -- `mupdf.batch.textAll` / `renderAll` fan the pages of a document out over every CPU core, in page order, with per-page error isolation
- **Thread safety** -- `Context.initThreadSafe()` + `clone()` for multi-threaded use
- **Crash-safe on malformed input** -- every throwing MuPDF call is wrapped in `fz_try`; fuzzed with `zig build fuzz`
- **Bounded on hostile input** -- `CancelToken` / `Watchdog` stop any page operation at a deadline (`error.Timeout`), `Document.openPdfFromMemory` refuses everything that is not a PDF, and six MuPDF endless-loop bugs are patched (see [docs/PROCESSING_LIMITS.md](docs/PROCESSING_LIMITS.md))
- **HTTP server** -- multi-threaded server with `/info`, `/text`, `/text-all`, `/search`, `/render` endpoints, request timeouts and size limits

## Quick Start

```bash
git clone --recurse-submodules https://github.com/celeroncoder/zig-mupdf.git
cd zig-mupdf
zig build test          # Run 216 tests
zig build run -- examples/example.pdf   # Run pdf-info example
```

## Supported formats

The build compiles a trimmed MuPDF (see the `mupdf_cflags` in `build.zig`). The formats marked `-Dhtml` come with MuPDF's HTML engine, which is built by default and can be left out (see [Build options](#building-from-source) and [docs/BUILD_OPTIONS.md](docs/BUILD_OPTIONS.md)):

| Format | Supported | Notes |
|---|:---:|---|
| PDF | ✅ | Full read support; write/edit via `save`, pages, annotations, metadata |
| XPS | ✅ | OpenXPS / XPS |
| SVG | ✅ | |
| CBZ | ✅ | Also CBT, ZIP and TAR archives of images (no CBR/RAR) |
| Images | ✅ | PNG, JPEG, JPEG 2000, TIFF, BMP, GIF, PNM, PSD, JBIG2 (JPEG XR is not available) |
| EPUB | ✅ `-Dhtml` | |
| HTML | ✅ `-Dhtml` | HTML and XHTML |
| TXT | ✅ `-Dhtml` | |
| FB2 | ✅ `-Dhtml` | FictionBook; MOBI likewise |
| Office | ✅ `-Dhtml` | DOCX, XLSX, PPTX, HWPX: text content only, as in MuPDF |
| Markdown | ❌ | Needs cmark-gfm, which is not vendored (`FZ_ENABLE_MD=0`) |

EPUB, HTML, FB2, MOBI, TXT and Office documents are reflowable: they are laid out at 400 x 600 points with 11 point text, the size PyMuPDF uses, and there is no API yet to choose another.

Unsupported formats fail in `Document.open` / `openFromMemory` with `error.OpenFailed`; so do the `-Dhtml` formats in a build with `-Dhtml=false`.

MuPDF recognises a format by the content of the file, not by the type the caller names. An upload declared as PDF that is really an SVG, an image or (with `-Dhtml`) an EPUB or HTML document is opened as what it is, by the library and by the HTTP server alike.

Other trimmed features:

- **Fonts:** built in are the 14 standard PDF fonts (URW Base14 clones), the Droid Sans Fallback CJK font (`-Dcjk-fonts`, on by default) and, with the HTML engine, Charis SIL. The Noto fallback fonts for other scripts are compiled out. PDFs that *embed* their fonts (the common case) render and extract correctly in any script, and so does CJK text in a font that is not embedded. Text drawn with a **non-embedded** Arabic, Devanagari or other non-Latin, non-CJK font has no fallback font, so it renders as blank/missing glyphs; its text is still extracted if the font carries a `ToUnicode` map or a standard encoding. With `-Dcjk-fonts=false` there is no CJK fallback either, and the text of a non-embedded CJK font that relies on a predefined CMap is extracted as wrong characters.
- **HarfBuzz text shaping:** compiled with the HTML engine (`-Dhtml`, on by default). It lays out reflowable formats and the appearance of rich-text form fields and annotations; rendering existing PDF content does not use it.
- **OCR** (Tesseract/Leptonica) and **JavaScript** (MuJS, PDF form scripts) are compiled out (`FZ_ENABLE_OCR=0`, `FZ_ENABLE_JS=0`).

Coming from PyMuPDF? See the [migration guide](docs/MIGRATION.md) and the
[feature parity matrix](docs/FEATURE_PARITY.md).

## Usage

```zig
const mupdf = @import("mupdf");

pub fn main() !void {
    var ctx = try mupdf.Context.init();
    defer ctx.deinit();

    var doc = try mupdf.Document.open(&ctx, "document.pdf");
    defer doc.deinit();

    // Metadata
    const allocator = std.heap.page_allocator;
    var metadata = try doc.getAllMetadata(allocator);
    defer metadata.deinit();

    // Render page 0 to PNG
    var page = try doc.loadPage(0);
    defer page.deinit();

    var pixmap = try page.toPixmap(2.0, 0.0); // 2x scale
    defer pixmap.deinit();
    try pixmap.savePng("page0.png");

    // Extract text
    const text = try page.getText(allocator);
    defer allocator.free(text);

    // Search
    const hits = try page.search("keyword", allocator);
    defer allocator.free(hits);

    // Extract images
    const images = try page.getImages(allocator);
    defer allocator.free(images);
    for (images) |img_info| {
        var img = try page.loadImage(img_info.xref);
        defer img.deinit();
        var img_pix = try img.toPixmap();
        defer img_pix.deinit();
        try img_pix.savePng("extracted.png");
    }
}
```

## Thread safety

A `Context` must never be used by two threads at once. Either give each thread an independent context:

```zig
var ctx = try mupdf.Context.init(); // per thread, shares nothing
defer ctx.deinit();
```

or create one lock-enabled base context and clone it per thread. Clones share the resource store and font/glyph caches:

```zig
var base = try mupdf.Context.initThreadSafe(); // mutexes for FZ_LOCK_MAX
defer base.deinit();                            // after every clone is gone

// in each thread:
var ctx = try base.clone();
defer ctx.deinit();
```

Documents and pages belong to the context that opened them. With clones, prefer independent contexts when threads process unrelated, untrusted documents. MuPDF 1.28's shared store compares keys across documents, and `VERIFICATION.md` (Issue 3) describes the race this causes. `Document.deinit` closes the drop-time part of that race.

## Parallel batch operations

`mupdf.batch` processes all pages of a document (or a range) on several threads at once. Each worker thread gets its own independent `Context` and opens its own `Document` over the caller's bytes (borrowed read-only, not copied), so no MuPDF state is shared between threads and the shared-store race above cannot occur. That is why the batch functions take the file's bytes (or a path) and not an opened `Document`.

```zig
var result = try mupdf.batch.textAllFile(allocator, "book.pdf", .{});
defer result.deinit();

for (result.pages) |p| {            // always in page order
    if (p.data) |text| {
        std.debug.print("page {d}: {d} bytes\n", .{ p.page, text.len });
    } else {                        // this page failed; the others are still here
        std.debug.print("page {d}: {s}\n", .{ p.page, mupdf.formatError(p.err.?) });
    }
}
```

| Function | Result per page |
|---|---|
| `batch.textAll(allocator, data, magic, opts)` / `textAllFile(allocator, path, opts)` | Plain text, byte-identical to `page.getText` |
| `batch.renderAll(allocator, data, magic, opts)` / `renderAllFile(allocator, path, opts)` | Tightly packed RGB samples plus `width`, `height`, `components` (no PNG encoding) |

`Options`: `start` / `end` (page range, `end` exclusive), `max_threads` (0 = one per CPU, capped at 64 and at the page count), `scale` (render only), `password`, `max_store` (resource store budget split across the workers), `quiet` (drop MuPDF warnings, which otherwise print once per worker).

* **Ordering.** `result.pages[i]` is page `start + i`, whichever thread finished first.
* **Errors.** A page that fails to load, extract or render has `data == null` and `err` set; the remaining pages are still returned. The call itself fails only when the whole document is unusable (does not open, wrong or missing password, broken page tree, invalid range).
* **Allocator.** The allocator you pass does not have to be thread-safe; workers reach it through a mutex.
* **Threads.** They are spawned per call and joined before it returns; the calling thread is one of the workers. If a thread cannot be spawned, the batch runs with fewer. `result.threads_used` says how many took part.
* **Memory.** `renderAll` keeps every rendered page in memory (about 1.4 MB per US Letter page at scale 1). Use `start` / `end` to work through a large document in slices.

All 72 pages of `examples/example.pdf` on a 2-vCPU VM, open included (median of 15; [full table](benchmarks/BENCHMARK_REPORT.md#5-whole-document-batch-sequential-vs-parallel)):

| All pages | sequential loop | `batch`, 2 threads | speedup | PyMuPDF in-process | PyMuPDF, 2-process warm pool |
|---|---:|---:|---:|---:|---:|
| Text | 693 ms | **364 ms** | 1.90× | 745 ms | 374 ms |
| Render 1×, no PNG | 990 ms | **571 ms** | 1.73× | 977 ms | not measured |

PyMuPDF cannot do this inside one process because of the GIL. Its multiprocessing recipe gets close on text once the pool is running, at the cost of worker processes and pickling. Scaling beyond 2 cores has not been measured.

## HTTP Server

```bash
zig build run-server -Doptimize=ReleaseFast -- 8080 --workers 4
```

The main thread reads requests with a non-blocking `poll()` loop and hands only complete requests to a fixed pool of worker threads. Each worker has its own MuPDF context. Idle or slow clients never occupy a worker.

Each worker also keeps recently used documents open, keyed by their bytes (a hit needs an equal hash *and* equal bytes). A document is cached the second time its bytes arrive at that worker, so a repeat upload skips parsing and xref repair on every endpoint, including `/render` in any format. `/text` and `/text-all` share the cached text of each page: `/text-all` on a cached document returns the pages it already holds and runs the parallel batch only over the pages still missing. The batch threads read the request's bytes on their own contexts and never touch the cache. One-off uploads are opened and dropped as before. HTTP/1.1 connections are kept alive unless the client sends `Connection: close`.

| Flag | Default | Meaning |
|---|---|---|
| `[port]` | `8080` | TCP port (positional) |
| `--workers N`, `-w N` | CPU count | Worker threads |
| `--queue N` | `1024` | Complete requests waiting for a worker; `503` beyond |
| `--max-connections N` | `1024` | Connections being read or idle in keep-alive at once; `503` beyond |
| `--read-timeout-ms N` | `10000` | Request head must arrive within N ms of accept; body must progress every N ms (`408`). Also `SO_RCVTIMEO` |
| `--write-timeout-ms N` | `10000` | `SO_SNDTIMEO` for responses |
| `--max-header-bytes N` | `16384` | Request line + headers limit (`431`) |
| `--max-body-bytes N` | `52428800` | `Content-Length` limit (`413`) |
| `--store-mb N` | `256` | Total MuPDF resource store budget, split across workers |
| `--batch-threads N` | CPU count | Threads one `/text-all` request may use, including its worker. The extra threads are one server-wide budget shared by all concurrent `/text-all` requests |
| `--doc-cache N` | `64` | Per-worker document cache budget in MiB (`0` disables it) |
| `--doc-cache-entries N` | `8` | Max documents cached per worker |
| `--shared-store` | off | Clone all worker contexts from one `initThreadSafe()` base (shared store and caches) instead of independent contexts |
| `--process-timeout-ms N` | `30000` | Processing deadline per request, from the moment a worker picks it up. Past it the client gets `422` with `{"error":"Processing deadline exceeded"}` and the worker carries on (`0` disables it) |
| `--stuck-exit-ms N` | `60000` | Exit with status 70 when a worker is still busy N ms after its deadline fired, so that a supervisor restarts the server (`0` = never). See below |
| `--pdf-only` | off | Open uploads with the PDF parser only; anything else gets `400`. Without it MuPDF opens whatever the content is (XPS, SVG, EPUB, HTML, Office, images), whatever the client calls it |

Malformed requests get `400` (bad or conflicting `Content-Length`, or a body shorter than `Content-Length`). Chunked uploads get `411`. PDFs with a broken page tree get `422`.

**Untrusted uploads.** A request that is still being processed after `--process-timeout-ms` is stopped and answered with `422 Unprocessable Entity` (not `503`: that means "busy, try again" here, and the same file would only run into the deadline again). The document is dropped from the worker's cache; the worker, its MuPDF context and the rest of its cache are untouched. The deadline is cooperative: MuPDF checks it between the drawing operations of a page, not inside one. A single huge image decode, path fill or document repair therefore runs to its end, and a MuPDF bug that loops inside one operation is not interrupted at all. `--stuck-exit-ms` is the backstop for that: the server logs the stuck worker and exits, on the assumption that something restarts it (requests in flight on other workers are lost with it). Run it under a supervisor, or set `--stuck-exit-ms 0` and accept a pinned core. If the service only expects PDFs, run it with `--pdf-only`. [docs/PROCESSING_LIMITS.md](docs/PROCESSING_LIMITS.md) has the details.

```bash
# PDF metadata
curl -X POST -F "file=@doc.pdf" http://localhost:8080/info

# Extract text from page 0
curl -X POST -F "file=@doc.pdf" -F "page=0" http://localhost:8080/text

# Extract text from every page in parallel (optional: -F "start=10" -F "end=20")
curl -X POST -F "file=@doc.pdf" http://localhost:8080/text-all
# -> {"page_count":72,"start":0,"end":72,"threads":2,"failed":0,"pages":[{"page":0,"text":"..."}, ...]}
#    a page that fails is {"page":N,"error":"..."}; the other pages are still returned
#    "threads" is 0 when every page came from the worker's document cache

# Search
curl -X POST -F "file=@doc.pdf" -F "page=0" -F "query=hello" http://localhost:8080/search

# Render page to PNG (fast encoder; format=png-small for MuPDF's slower, smaller PNG; format=jpeg&quality=85 for JPEG)
curl -X POST -F "file=@doc.pdf" -F "page=0" -F "scale=2" -o page.png http://localhost:8080/render
```

## Benchmarks

Tested against PyMuPDF 1.28 (FastAPI + uvicorn) with a 72-page, 1.3 MB PDF on a 2-vCPU VM (2026-10-17).

Throughput with both servers at 2 workers (`uvicorn --workers 2`):

| Endpoint | concurrency | zig-mupdf req/s | PyMuPDF req/s | zig p95 | PyMuPDF p95 |
|---|---:|---:|---:|---:|---:|
| `/text` | 1 | 54.3 | 40.1 | 20.6 ms | 27.8 ms |
| `/text` | 8 | 89.4 | 72.0 | 121.5 ms | 159.6 ms |
| `/render` 2x | 1 | 11.5 | 10.5 | 94.1 ms | 100.5 ms |
| `/render` 2x | 8 | 19.9 | 17.9 | 488.0 ms | 599.3 ms |

In-process the engines are equal (both are MuPDF 1.28). Text extraction is 1.14× faster in Zig, render+PNG is 1.00–1.04×, and open is 0.97× (PyMuPDF slightly faster). The HTTP-level gains come from lower server overhead, not from the engine.

See [benchmarks/BENCHMARK_REPORT.md](benchmarks/BENCHMARK_REPORT.md) for methodology and full results. To reproduce: `benchmarks/benchmark.py` (sequential), `benchmarks/concurrency_benchmark.py` (c=1/2/4/8), `benchmarks/engine_benchmark.py` (in-process; uses `zig build bench-engine`), and `benchmarks/batch_benchmark.py` (whole-document sequential vs parallel; uses `zig build bench-batch`).

## API Reference

### Core Types

| Type | Description |
|---|---|
| `Context` | MuPDF context (one per thread; `init()`, `initThreadSafe()`, `clone()`) |
| `Document` | Opened document (PDF, XPS, SVG, CBZ, image, EPUB, HTML, ...; see [Supported formats](#supported-formats)) |
| `Page` | Single page with render/text/search/images |
| `Pixmap` | Rendered pixel buffer with PNG/JPEG export |
| `Matrix` | 2D affine transformation |
| `TextPage` | Structured text with block/line/char iteration |
| `SearchHit` | Search result with bounding quad |
| `ImageInfo` | Embedded image metadata |
| `Image` | Loaded image for extraction |
| `Link` | Hyperlink with URI and rect |
| `batch.BatchResult` / `batch.PageOutcome` | Ordered per-page results of `batch.textAll` / `batch.renderAll` |

### Document Methods

```zig
Document.open(ctx, path)                    // Open from file
Document.openFromMemory(ctx, data, magic)   // Open from memory, ZERO-COPY: `data` must outlive the document (see below)
Document.openFromMemoryCopy(ctx, data, magic) // Open from a private copy; `data` may be freed right away
Document.openPdfFromMemory(ctx, data)       // Open as PDF and nothing else (zero-copy). The calls above let MuPDF pick the format from the content
Document.openFromMemoryWith(ctx, data, .{ .magic = ".xps", .strict_format = true, .copy = false }) // Any declared type, binding
ctx.setCancelToken(&token)                  // CancelToken: token.cancel() / a Watchdog deadline stops page operations with error.Aborted / error.Timeout
doc.pageCount()                             // Number of pages (Error!i32: fails on broken page trees)
doc.loadPage(n)                             // Load page by index
doc.getMetadata(key, allocator)             // Single metadata value
doc.getAllMetadata(allocator)                // All metadata
doc.save(path, options)                     // Save with options (garbage, clean, encryption, ...)
doc.saveToMemory(allocator, options)        // Save to a byte slice
doc.isEncrypted() / doc.permissions()       // Still locked? (PyMuPDF is_encrypted) / permissions
doc.hasEncryption()                         // File is encrypted at all
doc.insertPdf(&src, options)                // Merge a page range from another PDF
doc.newPage(at, width, height)              // Blank page
doc.copyPage(n, to) / doc.movePage(n, to)   // Duplicate / reorder
doc.deletePage(n) / doc.rearrangePages(order)
doc.loadOutline() / doc.setToc(entries, allocator)  // Read / write bookmarks
doc.isPdf()                                 // Document properties
doc.needsPassword() / doc.authenticate(pw)  // Error!bool; needsPassword() is safe after authenticate
```

> **`openFromMemory` borrows your buffer.** It no longer copies `data` (that copy cost 1 ms on a 6.9 MB file and 22 ms on a 50 MB one). The slice must stay valid and unmodified until the `Document` **and every `Page` loaded from it** are deinitialized, because MuPDF reads objects lazily. The usual pattern is already safe, since defers run in reverse order:
>
> ```zig
> const data = try std.fs.cwd().readFileAlloc(allocator, path, max);
> defer allocator.free(data);            // runs last
> var doc = try mupdf.Document.openFromMemory(&ctx, data, "application/pdf");
> defer doc.deinit();                    // runs first
> ```
>
> If the buffer cannot outlive the document (for example you return the `Document` from the function that owns the bytes), call `openFromMemoryCopy`, which keeps the old copying behaviour.

### Page Methods

```zig
page.bounds() / page.width() / page.height()   // Dimensions (Error!Rect / Error!f32)
page.rotation()                                  // Rotation (0/90/180/270)
page.toPixmap(scale, rotation)                   // Render to pixmap
page.toPixmapWithMatrix(matrix)                  // Render with matrix
page.render(options)                             // Render with dpi, colorspace, alpha, clip, annots
page.setRotation(degrees)                        // Rotate the page
page.getText(allocator)                          // Plain text, MuPDF layout (one line per block)
page.getWords(allocator, options)                // Words with boxes
page.getBlocks(allocator, options)               // Paragraph blocks with boxes
page.getTextAs(format, allocator, options)       // text_pymupdf / html / xhtml / xml / json / rawjson
page.getTextAs(.text_pymupdf, allocator, mupdf.TextOptions.pymupdf) // Byte-identical to PyMuPDF's page.get_text()
page.getTextbox(rect, allocator)                 // Text inside a rectangle
page.extractText(options)                        // Structured TextPage (blocks/lines/spans/chars)
page.createAnnotation(type) / getAnnotations()   // Annotations
page.applyRedactions(options)                    // Permanently remove redacted content
page.getWidgets()                                // Form fields (read and fill)
page.search(needle, allocator)                   // Search hits
page.getImages(allocator)                        // Image list (PyMuPDF get_images(full=True))
page.loadImage(xref)                             // Load image by xref (decoded pixels)
doc.extractImage(allocator, xref)                // Stored image file (PyMuPDF extract_image)
page.loadLinks()                                 // Link list
```

### Pixmap encoding

```zig
pixmap.savePng(path)                                       // PNG file (MuPDF encoder)
pixmap.toPng(allocator)                                    // PNG bytes (MuPDF encoder: zlib 6, no row filter)
pixmap.toPngWith(allocator, .{ .compression = .fast })     // PNG bytes, ~3-4x faster encode
pixmap.toJpeg(allocator, 85)                               // JPEG bytes (no alpha)
```

`.fast` writes the same pixels (verified lossless against `.default`) with zlib level 1 and a filter picked from the content: text/vector pages are ~8-18% larger, photo-heavy pages ~30% smaller. A 2x text page goes from 37 ms to 13 ms end to end (render + encode). The HTTP server uses `.fast` for `/render`. See [Section 4 of the benchmark report](benchmarks/BENCHMARK_REPORT.md#4-png-encoding-khu-8).

## Building from Source

Requirements: [Zig 0.15.2+](https://ziglang.org/download/)

```bash
git clone --recurse-submodules https://github.com/celeroncoder/zig-mupdf.git
cd zig-mupdf
zig build                           # Debug build
zig build -Doptimize=ReleaseFast    # Release build
zig build test                      # Run tests
zig build fuzz -- 3000 1            # Mutation fuzz loop (iterations, seed[, corpus dir[, cancel one mutant in N]])
zig build fuzz-xps -- 200000 1      # Structure-aware XPS page fuzz loop (iterations, seed[, full|no-render|no-dash])
zig build bench-cancel -Doptimize=ReleaseFast -- examples/example.pdf 0 200   # Cost of an idle CancelToken per page operation
zig build bench-engine -Doptimize=ReleaseFast -- examples/example.pdf 30   # In-process engine timings
zig build bench-open-render -Doptimize=ReleaseFast -- examples/example.pdf 20 0 2   # Per-phase open/load/render timings (no PNG)
zig build bench-batch -Doptimize=ReleaseFast -- text examples/example.pdf 2 10   # All-pages text with 2 threads (0 = sequential)
python scripts/text_parity.py check   # Diff plain text against PyMuPDF page by page (needs pymupdf, fonttools, a ReleaseFast build)
```

Build options:

| Option | Default | Meaning |
|---|---|---|
| `-Doptimize=` | `Debug` | Use `ReleaseFast` for serving and benchmarks |
| `-Dcjk-fonts=false` | `true` | Leave out the Droid Sans Fallback CJK font (3.6 MB). CJK text in fonts that are not embedded is then extracted as wrong characters |
| `-Dhtml=false` | `true` | Leave out MuPDF's HTML engine and HarfBuzz (2.6 MB, and a clean build is 2 to 4 times faster). EPUB, MOBI, FB2, HTML, TXT and Office files then fail to open, and rich-text form fields without an appearance stream extract differently from PyMuPDF |
| `-Dmupdf-patches=false` | `true` | Compile the vendored MuPDF without the fixes in `patches/mupdf` (see `patches/README.md`). Only for reproducing the upstream bugs: such a build hangs on the files in `tests/fixtures/malformed_xps_*` and `tests/fixtures/slow/stroke_*` |
| `-Dsanitize-mupdf=true` | `false` | Compile the vendored MuPDF C code with UBSan. Off by default because upstream MuPDF trips UBSan on ordinary input (misaligned XML allocator, signed overflows). Zig code always keeps its safety checks |

With both options on, the text extracted is byte-identical to PyMuPDF's on every document compared; [docs/BUILD_OPTIONS.md](docs/BUILD_OPTIONS.md) has the measured cost of each (binary size, memory, speed, build time).

MuPDF and all its dependencies (freetype, zlib, libjpeg, openjpeg, jbig2dec, lcms2, HarfBuzz, etc.) are compiled from source -- no system libraries required.

## Project Structure

```
src/
  root.zig          Public API exports
  document.zig      Document, Page, Pixmap, Matrix, TextPage, Image, etc.
  context.zig       MuPDF context wrapper
  batch.zig         Parallel all-pages text extraction and rendering
  error.zig         Error types
  c.zig             Low-level C bindings
  text_modes.zig    Words, blocks, spans and PyMuPDF-style JSON on top of TextPage
  mupdf_shim.h/c    C shim for bitfields and safe error handling
  mupdf_shim_parity.h/c  C shim for the PyMuPDF-parity features
  embedded_data.zig  Fonts and hyphenation data for -Dcjk-fonts / -Dhtml
  parity_test.zig   Tests for those features (expected values from PyMuPDF)
  pymupdf_text_test.zig  Plain text compared with PyMuPDF's stored output
docs/
  FEATURE_PARITY.md  What PyMuPDF offers vs what is here
  MIGRATION.md       PyMuPDF -> zig-mupdf recipes (snippets compiled by the tests)
  BUILD_OPTIONS.md   -Dcjk-fonts and -Dhtml: what they change and what they cost
  PROCESSING_LIMITS.md  Deadlines, cancellation, PDF-only opens: what bounds a hostile file
  upstream/          MuPDF bug reports, ready to file
patches/mupdf/       Fixes to the vendored MuPDF, applied at build time (patches/README.md)
tools/apply_patch.zig  The build-time patch applier
examples/
  pdf_info.zig      CLI example
  server.zig        HTTP server
  example.pdf       Sample PDF for testing
tests/
  fuzz.zig          Mutation fuzz loop (zig build fuzz)
  fuzz_xps.zig      Structure-aware XPS page fuzz loop (zig build fuzz-xps)
  fixtures/slow/    Small valid PDFs that take for ever without a deadline or a patch
  fixtures/         Test PDFs, crafted malformed PDFs, one sample per format
  fixtures/pymupdf_text/  Generated corpus with PyMuPDF's get_text("text") output
scripts/text_parity.py    Generates that corpus and diffs zig-mupdf against PyMuPDF
scripts/repro/      Reproduction scripts for VERIFICATION.md
benchmarks/
  python_server.py  PyMuPDF comparison server
  benchmark.py      Sequential benchmark runner
  concurrency_benchmark.py  Throughput/latency at concurrency 1/2/4/8
  engine_bench.zig, engine_benchmark.py  In-process engine comparison
  batch_bench.zig, batch_benchmark.py    Whole-document sequential vs parallel
  loadgen.py        Closed-loop load generator
generated/
  fonts/            Base14 font data (URW CFF fonts as C arrays)
```

## License

The Zig wrapper code in this repository is [MIT licensed](LICENSE). **MuPDF**, which every binary built here statically links, is licensed under the [GNU AGPL-3.0](https://www.gnu.org/licenses/agpl-3.0.html), or under a [commercial license](https://artifex.com/licensing/) from Artifex Software. The MIT license covers only the wrapper; the combined binaries are bound by MuPDF's terms.

> **Hosting the HTTP server is covered by the AGPL.** If you run `mupdf-server` (or any network service built on this library) for users other than yourself, AGPL-3.0 section 13 requires you to offer those users the complete corresponding source code of the program you run, including your modifications, under the AGPL. If you can't do that (for example, for a closed-source SaaS), you need an Artifex commercial license. This is not legal advice; check MuPDF's licensing page and your own counsel.
