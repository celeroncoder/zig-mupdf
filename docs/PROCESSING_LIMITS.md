# Processing limits: what bounds a hostile document

A service that extracts from uploaded documents has to assume that some of
them are built to hurt it. Crashes are covered elsewhere (every MuPDF call is
wrapped, see `VERIFICATION.md`). This page is about time: a small file that
keeps a worker busy for ever.

It started with KHU-28: a 1.2 KB XPS file, one byte away from a valid one,
that MuPDF never finishes interpreting, declared as a PDF by the client and
opened as XPS anyway. Three things came out of it, and they cover different
parts of the problem.

| Layer | What it does | What it does not do |
|-------|--------------|---------------------|
| [Fixes to MuPDF](#1-fixes-to-mupdf) | Removes six ways a ~1 KB file loops inside MuPDF | Find the bugs nobody has met yet |
| [Deadlines](#2-deadlines-canceltoken-and-watchdog) | Stops any page operation that MuPDF can interrupt, with `error.Timeout` and nothing leaked | Reach inside one drawing operation, or stop a loop that is a bug |
| [PDF-only open](#3-pdf-only-open) | Keeps every non-PDF parser away from the input | Protect against a hostile PDF |
| [Stuck-worker exit](#the-server) (server) | Ends the process when a worker outlives its deadline | Keep the other requests of that process |

No single one is enough. The deadline is the general answer but is
cooperative; the fixes cover the known cases where it cannot act; the strict
open removes most of the code a hostile file could aim at; and the exit is
what is left when all of that fails.

## 1. Fixes to MuPDF

`patches/mupdf/` holds six fixes to the vendored MuPDF 1.28.6, applied at
build time (`patches/README.md`). Each one closes a loop that a file of about
1 KB could keep running for hours or for ever, inside a single MuPDF function
where the cookie is not polled:

| # | Where | Trigger | Reached by |
|---|-------|---------|-----------|
| 1 | XPS path data | A number after a close-path command: `Data="Z 10,10 ..."` | Any page operation on an XPS |
| 2 | XPS glyph indices | `Indices="x"` | Any page operation on an XPS |
| 3 | XPS gradients | A repeating gradient much smaller than the area it fills | Any page operation on an XPS |
| 4 | XPS tiling brushes | A tile much smaller than the area it fills (the tile count overflows) | Text extraction and other non-rendering operations on an XPS |
| 5 | Stroker, dashes | A dashed line to a coordinate around 1e18, or along an axis the transform squashes | **Rendering** any format, valid PDFs included |
| 6 | Stroker, round joins and caps | A line width around 1e18 with round joins or caps | **Rendering** any format, valid PDFs included |

The first is the KHU-28 file. The others were found by fuzzing the patched
build (below). PyMuPDF 2.2 hangs or runs out of memory on six of the seven
reproducers; `docs/upstream/README.md` has the table and a ready-to-file
report for each bug. Nothing has been filed upstream yet.

Numbers 5 and 6 matter beyond XPS: they are in the rasteriser every format
shares, and their reproducers are valid PDFs of about 500 bytes
(`tests/fixtures/slow/stroke_*.pdf`). They only affect rendering. Text
extraction, `hasDrawings`, `countDrawings`, `countImages` never rasterise a
stroke.

`zig build -Dmupdf-patches=false` builds MuPDF as upstream ships it, to
reproduce the bugs.

### Fuzzing

Two loops, both under `tests/`:

- `zig build fuzz -- <iterations> <seed> <corpus dir>` mutates the bytes of
  whole files. It now ends the run when one mutant takes longer than 60 s
  (before, a hang looked like a slow run), and cancels one mutant in four at a
  random allocation to exercise the abort paths.
- `zig build fuzz-xps -- <iterations> <seed> [mode]` writes XPS page XML: a
  random tree of paths, canvases, glyphs and brushes whose attributes are
  built from the XPS mini-languages with a heavy dose of malformed tokens.
  Byte mutation rarely gets past the ZIP container; this is what found bugs 2
  to 6. Every page runs under a 1 s deadline, as it would in the server, and
  the loop fails when a page is still running 20 s later.

Results on the final build (ReleaseFast, 8 cores):

FUZZ_RESULTS

"Stopped by the deadline" are pages that describe an enormous amount of work
legitimately, mostly tiling brushes nested inside tiling brushes. MuPDF polls
the cookie between XPS elements, so the deadline ends them; that is the
deadline doing its job, not a hang.

Two things the fuzzing showed that are not fixed:

- **Work proportional to the page, inside one operation.** `getImageInfo`
  turns every shading into an image at page size (PyMuPDF does the same for
  `get_image_info()`), and a renderer fills what it is told to. A page that
  claims to be millions of units tall makes one such step very long, and no
  deadline reaches inside it. The XPS fuzzer skips rendering and
  `getImageInfo` for pages above 1 megapixel or 16384 units a side, as a
  service should refuse to render pages beyond a size it chooses
  (`page.bounds()` is cheap and safe to ask first).
- **A small leak in MuPDF's HTML engine on malformed input.** After 20,000
  mutants of `tests/fixtures/formats`, 146 blocks (56 KB) allocated by MuPDF
  are still held when the context is dropped; after 5,000 it is 25 blocks.
  The numbers are the same whether no mutant, one in four or every mutant is
  cancelled, so cancellation is not the cause, and they are zero for the PDF,
  XPS, SVG and image fixtures. It comes with the HTML engine (`-Dhtml`,
  KHU-27) and has not been tracked down.

## 2. Deadlines: `CancelToken` and `Watchdog`

MuPDF can be asked to stop through a "cookie" it polls while it works.
`mupdf.CancelToken` wraps one; `mupdf.Watchdog` is a thread that fires tokens
at their deadlines.

```zig
var token = mupdf.CancelToken{};
ctx.setCancelToken(&token);          // every page operation on ctx now honours it
defer ctx.setCancelToken(null);

var watchdog = mupdf.Watchdog{};     // one thread, any number of tokens
try watchdog.start();
defer watchdog.stop();

watchdog.arm(&token, 2 * std.time.ns_per_s);
defer watchdog.disarm(&token);
const text = page.getText(allocator) catch |err| switch (err) {
    error.Timeout => ...,            // the deadline fired
    else => return err,
};
```

`token.cancel()` from any thread does the same without a deadline and yields
`error.Aborted`. After either, `token.reset()` makes the token good again.

**The token lives on the `Context`,** not in each call's arguments: MuPDF runs
pages in many places (the text paths alone have four), and one switch that
covers them all cannot be forgotten at a call site. It occupies MuPDF's
context user pointer (`fz_set_user_context`). A token serves one context at a
time, since MuPDF writes progress counters into the cookie; to stop several
threads at once, give each its own token and `link()` them to a parent, which
is what `batch.Options.cancel` does.

**What stops:**

| Call | With a fired token |
|------|--------------------|
| `Page.getText`, `getTextAs`, `getWords`, `getBlocks`, `getTextbox`, `extractText`, `search` | Stopped mid-page |
| `Page.render`, `toPixmap`, `toPixmapWithMatrix` | Stopped mid-page |
| `Page.hasDrawings`, `countDrawings` | Stopped mid-page |
| `Page.countImages`, `getImageInfo` | Stopped mid-page (the `xrefs` pass of `getImageInfo`: between its two steps) |
| `Document.loadPage`, `Page.getImages`, `Document.extractImage` | Not interruptible in MuPDF: refuse to start, so a loop over pages or images ends at its next step |
| `batch.textAll`, `batch.renderAll` with `Options.cancel` | Every worker stopped; the call fails as a whole |

A stopped call returns `error.Timeout` or `error.Aborted` and never a partial
result. MuPDF itself returns normally from a run its cookie stopped, with
half a page of text or half a rendering; the shims turn that into an error and
free what was built. `hasDrawings` uses the same cookie to stop at the first
path it finds, and hands the token back untouched.

**What does not stop.** The cookie is polled between the content-stream
operators of a PDF page, between display-list nodes and between the elements
of an XPS page. Inside one of those steps MuPDF does not look: decoding one
image, filling or stroking one path, painting one shading, and also opening or
repairing a document, laying out an EPUB or HTML document, and all of SVG. A
long step finishes before the abort is noticed. A step that never finishes,
because of a bug like the ones in section 1, is not stopped at all. Nothing
running in the same process can change that; ending the process can, which is
what the server's `--stuck-exit-ms` does.

**Nothing leaks, and the worker stays usable.** `src/cancel_test.zig` runs
MuPDF on an allocator that is leak-checked (`mupdf.testing.TrackingAllocator`
over `std.testing.allocator`) and cancels each of the eleven operations at
every allocation it makes (every 80th part of them on allocation-heavy
calls), on five documents: 2,054 cancellation points per run, 1,973 of which
stop MuPDF in the middle of the call (the rest fire after its last poll, and
the call completes with the full result). After each one the same page object
gives the same result as before, and at the end MuPDF holds no memory. The fuzz loops add random cancellation points on malformed input.

**It costs nothing measurable.** `zig build bench-cancel` times every
operation on the same page without a token, with one attached, and with one
attached and armed on a watchdog around each call (what the server does),
interleaved and taking the fastest of 300 rounds:

BENCH_RESULTS

Arming and disarming is one uncontended mutex each way. The watchdog thread
sleeps while nothing is armed and otherwise wakes every 2 ms, so a deadline
fires up to 2 ms late.

## 3. PDF-only open

`Document.openFromMemory(ctx, data, "application/pdf")` does not mean "this is
a PDF". The second argument is a hint. MuPDF asks every compiled-in handler to
recognise the content first and lets any match outrank the declared type, so
an XPS, SVG, EPUB, FB2, HTML page, DOCX, CBZ or PNG opens as what it is. That
is how the KHU-28 file reached the XPS code through an endpoint meant for
PDFs. Since KHU-27 turned the HTML engine on by default, this build has as
many handlers as PyMuPDF.

PyMuPDF behaves the same: with 2.2, `pymupdf.open("pdf", data)` and
`pymupdf.open(stream=data, filetype="pdf")` open all of those formats with
`doc.is_pdf == False` (`docs/MIGRATION.md` has the table;
`scripts/repro/pymupdf_filetype_check.py` prints it). It has no strict mode. A
Python service can only check `doc.is_pdf` after the open, when the other
parser has already run.

zig-mupdf now has one:

```zig
var doc = try mupdf.Document.openPdfFromMemory(&ctx, data);   // OpenFailed unless it is a PDF
var doc2 = try mupdf.Document.openFromMemoryWith(&ctx, data, .{ .magic = ".xps", .strict_format = true });
```

With `strict_format` the handler is chosen from the declared type alone and
the content is never sniffed. For `"application/pdf"` only MuPDF's PDF parser
sees the bytes; it repairs damaged PDFs as before, and refuses everything
else. `batch.Options.strict_format` does the same for batches. The default is
unchanged: `openFromMemory` still sniffs, like PyMuPDF.

This removes exposure, not risk: four of the six bugs above are out of reach
of a PDF-only service, and two are not.

## The server

`examples/server.zig` uses all of it.

| Flag | Default | |
|------|---------|---|
| `--process-timeout-ms N` | `30000` | Deadline per request, from when a worker picks it up. `0` turns it off |
| `--stuck-exit-ms N` | `60000` | Exit with status 70 when a worker is still busy N ms after its deadline fired. `0` = never |
| `--pdf-only` | off | Open uploads as PDF only |

**A request that hits the deadline gets `422 Unprocessable Entity`** with
`{"error":"Processing deadline exceeded"}`. 422 is what this server already
answers when a document cannot be processed (a broken page tree, a missing
password); 503 here means "queue full, try again", and trying the same file
again would only spend the deadline again. The document is dropped from the
worker's cache, as after any failed request. The worker, its context and the
other cached documents are untouched, and the next request on that worker is
served normally; the server tests check exactly that, with MuPDF on the
leak-checking allocator. `/text-all` hands the same token to its batch
threads.

**A worker that does not come back** is in one of the steps the cookie cannot
reach. After one second the server logs it; after `--stuck-exit-ms` it exits
with status 70 so that whatever supervises it (systemd `Restart=always`, a
container restart policy) starts a fresh process. That drops the requests the
other workers were serving, which is why it waits a full minute by default,
and why it is a flag: without a supervisor, `--stuck-exit-ms 0` keeps the
server up with one worker fewer per stuck request. For a service that must
not lose in-flight requests, the stronger design is one process per worker
behind a dispatcher, which this example does not implement.

**`--pdf-only`** makes every open of an upload strict, including the cache's
and `/text-all`'s. Anything that is not a PDF gets `400 Failed to open PDF`.

Measured through the server (ReleaseFast, `--process-timeout-ms 500`):

SERVER_RESULTS
