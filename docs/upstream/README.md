# Bug reports for MuPDF upstream

Found in MuPDF 1.28.6 (the version vendored in `.context/mupdf`) while working
on KHU-28, by a fuzz loop that hit the first one and a structure-aware XPS
fuzzer written to look for more (`tests/fuzz_xps.zig`). Each note is written
to be filed as it is at <https://bugs.ghostscript.com> (product MuPDF). None
has been filed yet.

All six let a file of 0.5 to 1.3 KB keep a CPU busy without end, two of them
with unbounded memory growth, and none is interrupted by `fz_cookie.abort`:
the time goes into a loop inside one device call or one parser function.

| # | Note | Component | Formats | Reached by | Patch carried here |
|---|------|-----------|---------|-----------|--------------------|
| 1 | [xps-closepath-infinite-loop.md](xps-closepath-infinite-loop.md) | `source/xps/xps-path.c` | XPS | any page run | `patches/mupdf/0001` |
| 2 | [xps-glyph-indices-infinite-loop.md](xps-glyph-indices-infinite-loop.md) | `source/xps/xps-glyphs.c` | XPS | any page run | `0002` |
| 3 | [xps-gradient-unbounded-repeats.md](xps-gradient-unbounded-repeats.md) | `source/xps/xps-gradient.c` | XPS | any page run | `0003` |
| 4 | [xps-tile-grid-overflow.md](xps-tile-grid-overflow.md) | `source/xps/xps-tile.c` | XPS | any page run on a device without tiling (text, bbox, list devices) | `0004` |
| 5 | [stroke-dash-huge-lengths.md](stroke-dash-huge-lengths.md) | `source/fitz/draw-path.c` | all, PDF included | rendering | `0005` |
| 6 | [stroke-round-arc-segment-count.md](stroke-round-arc-segment-count.md) | `source/fitz/draw-path.c` | all, PDF included | rendering | `0006` |

"Any page run" means everything that interprets the page: text extraction,
rendering, bounding box, display list. MuPDF picks a document's handler from
its content, so a file named `.pdf` or opened with `filetype="pdf"` in
PyMuPDF reaches the XPS code all the same.

How each was confirmed: the reproducer was run against a build of this
repository with `-Dmupdf-patches=false` (plain 1.28.6) and against PyMuPDF 2.2
(its own MuPDF 1.28.6 binary), with a time limit and a 4 GB address-space cap.

| Reproducer | zig-mupdf, unpatched | PyMuPDF 2.2 `get_text()` | PyMuPDF 2.2 `get_pixmap()` |
|------------|----------------------|--------------------------|----------------------------|
| `tests/fixtures/malformed_xps_closepath_loop.xps` | never returns | never returns | never returns |
| `tests/fixtures/malformed_xps_glyph_indices_loop.xps` | never returns, memory grows | never returns | never returns |
| `tests/fixtures/malformed_xps_gradient_repeats.xps` | never returns | never returns | out of memory after 4 s |
| `tests/fixtures/malformed_xps_tile_grid_overflow.xps` | never returns | never returns | never returns |
| `tests/fixtures/slow/stroke_dash_huge_line.pdf` | render never returns | fine | fine (see the note) |
| `tests/fixtures/slow/stroke_dash_squashed_axis.pdf` | render never returns, memory grows | fine | out of memory after 4 s |
| `tests/fixtures/slow/stroke_round_join_huge_width.pdf` | render never returns | fine | never returns |

"Never returns" means killed after the time limit (6 to 10 s); from the code,
the first two loop for ever and the others need between hours and longer than
anyone will wait.

## Observed, not reported

- `fz_paint_triangle()` (`source/fitz/draw-mesh.c`) counts scanlines in a
  `float` and steps it with `y ++`, which stops advancing at 2^24. No input
  was found that gets a scissor that far down a page, so there is no
  reproducer and no patch.
- Work that is simply proportional to what the document asks for is not a bug
  in MuPDF, but nothing bounds it and the cookie is not polled inside it:
  nested XPS tiling brushes (each level multiplies the work; stopped by the
  cookie between elements), and a shading on a page millions of units tall
  when the text device turns it into an image (`FZ_STEXT_PRESERVE_IMAGES`).
  `docs/PROCESSING_LIMITS.md` covers what zig-mupdf does about these.
