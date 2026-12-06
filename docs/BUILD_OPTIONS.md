# Build options: CJK font and HTML engine

Two parts of MuPDF that PyMuPDF ships are optional in this build. Both are
**on by default**, because with them on the text zig-mupdf extracts is
byte-identical to PyMuPDF's on every document compared (see
[Plain text parity with PyMuPDF](FEATURE_PARITY.md#plain-text-parity-with-pymupdf)),
and the measured cost is a few megabytes of binary and nothing else.

| Option | Default | What it adds | Turn it off with |
|---|---|---|---|
| `-Dcjk-fonts` | `true` | Droid Sans Fallback, the CJK font PyMuPDF bundles (its `TOFU_CJK_EXT` configuration: no "Full" variant, no Source Han). CJK text in fonts that are not embedded is then extracted and rendered correctly. | `zig build -Dcjk-fonts=false` |
| `-Dhtml` | `true` | MuPDF's HTML layout engine with HarfBuzz shaping, the Charis SIL fonts and the hyphenation patterns. Opens EPUB, MOBI, FB2, HTML/XHTML, TXT and Office documents, and gives rich-text form fields and annotations that have no appearance stream the appearance PyMuPDF gives them. | `zig build -Dhtml=false` |

Zig code can read how the library was built from `mupdf.build_options.cjk_fonts`
and `mupdf.build_options.html`.

## What each option changes

**`-Dcjk-fonts=false`:** a CJK font that is not embedded in the document and
relies on a predefined CMap (`UniGB-UTF16-H`, `90ms-RKSJ-H`, ...) cannot be
loaded. MuPDF substitutes a Latin font, reads the two-byte character codes
as single bytes, and the text comes out as wrong characters. CJK text in
embedded fonts is not affected.

**`-Dhtml=false`:**

- EPUB, MOBI, FB2, HTML/XHTML, TXT and Office files fail to open with
  `error.OpenFailed`.
- A form field or free-text annotation that has no appearance stream and
  needs rich text layout (a `/RV` rich value, a `/DS` default style, or text
  outside the base-14 encodings) shows its plain value or nothing. Fields
  that carry an appearance stream, the normal case, are not affected.
- HarfBuzz, a C++ library, is not compiled: a clean build is faster (see
  below) and needs no C++ compiler support.

**With `-Dhtml=true`, the server accepts more than PDFs.** MuPDF picks the
format from the content of a file, not from the type the caller names, so an
upload declared as `application/pdf` that is really an EPUB or HTML document
is opened as one. PyMuPDF does the same, and the server already accepted SVG
and image uploads this way. The parsers behind the new formats (HTML, CSS,
EPUB, MOBI, Office XML) therefore see untrusted input. `zig build fuzz` now
takes non-PDF inputs; 90,000 mutations of 22 documents in these formats ran
without an abort or a hang.

Reflowable documents have no page size of their own. `Document.open` lays
them out at 400 x 600 points with 11 point text, which is what PyMuPDF applies
when it opens one (MuPDF's own default is 420 x 595 at 12 points), so pages
and line breaks match PyMuPDF's.

## Measured cost

Measured by `benchmarks/build_options_cost.py` on x86-64 Linux (4 vCPU),
Zig 0.15.2, `ReleaseFast`: four builds run alternately, median of 7 rounds.
Raw numbers are in `benchmarks/results/build_options_cost.json`.

### Binary size

MB (10^6 bytes); the difference from the build with both options off is in
parentheses.

| Build | `libmupdf.a` | Server | Server, stripped |
|---|---:|---:|---:|
| both off | 48.28 | 26.03 | 7.43 |
| `-Dcjk-fonts` only | 51.84 (+3.56) | 29.59 (+3.56) | 10.98 (+3.56) |
| `-Dhtml` only | 59.30 (+11.02) | 30.04 (+4.01) | 10.00 (+2.58) |
| both on (default) | 62.85 (+14.58) | 33.59 (+7.57) | 13.56 (+6.13) |

The CJK font is 3.56 MB of constant data. The HTML engine is 2.58 MB in a
stripped executable: HarfBuzz, the layout code, four Charis SIL fonts
(0.19 MB) and the hyphenation patterns (0.64 MB). The static library grows
more than the executables because it also holds the parts of HarfBuzz that
nothing links.

### Memory

Resident memory in MB. "Own" is the process's heap and stacks. "Binary" is
pages of the executable read from disk (code, and constant data such as the
built-in fonts); the kernel can drop and re-read these, and processes running
the same binary share them. A built-in font costs memory only for the pages
MuPDF actually reads.

Ordinary PDF (`examples/example.pdf`, 72 pages), one process, text of every
page then page 0 rendered at 2x:

| Build | Idle | After text: total (own + binary) | After render: total (own + binary) | Peak |
|---|---:|---:|---:|---:|
| both off | 4.1 | 10.9 (5.4 + 5.5) | 16.9 (11.2 + 5.7) | 17.0 |
| `-Dcjk-fonts` only | 4.0 | 10.8 (5.4 + 5.4) | 16.9 (11.2 + 5.7) | 16.9 |
| `-Dhtml` only | 4.2 | 11.2 (5.4 + 5.8) | 17.2 (11.2 + 6.0) | 17.4 |
| both on (default) | 4.2 | 11.4 (5.4 + 6.0) | 17.4 (11.2 + 6.2) | 17.5 |

The process's own memory is the same in all four builds. The CJK font adds
nothing on an ordinary document. The HTML engine adds 0.1 MB at idle and 0.3
to 0.5 MB of binary pages while working: the code is spread over more pages,
so more of them are touched (120 kB more code and 76 kB more constant data
resident in the server after the same request).

Server with 2 workers, the documents sent to `/text-all` one after the other:

| Build | Idle | After `example.pdf` | After the CJK page | After the rich text page (high-water mark) |
|---|---:|---:|---:|---:|
| both off | 5.2 | 27.3 | 27.6 | 27.7 |
| `-Dcjk-fonts` only | 5.2 | 27.2 | 28.3 | 28.4 |
| `-Dhtml` only | 5.2 | 27.4 | 27.7 | 28.6 |
| both on (default) | 5.2 | 27.2 | 28.3 | 29.0 |

Pages that use what the options add, one process each:

| Document | Build | After text | After render |
|---|---|---:|---:|
| CJK page, 4 fonts that are not embedded (`cjk_not_embedded.pdf`) | both off (wrong text) | 6.5 | 12.5 |
| | `-Dcjk-fonts` | 7.2 (+0.7) | 14.8 (+2.3) |
| 3,000 different Han characters in a font that is not embedded | both off (wrong text) | 6.8 | 12.8 |
| | `-Dcjk-fonts` | 6.9 (+0.1) | 13.9 (+1.1) |
| Form field needing rich text layout (`rich_text_no_appearance.pdf`) | both off (plain value) | 6.7 | 12.7 |
| | `-Dhtml` | 7.6 (+0.9) | 13.5 (+0.8) |

Using the CJK font costs at most the font itself (3.56 MB), and in these
measurements 0.1 to 2.3 MB: FreeType reads the tables and glyphs it needs,
not the whole file.

### Speed

Median milliseconds, `examples/example.pdf`:

| Build | Text of all 72 pages | Render page 0 at 2x |
|---|---:|---:|
| both off | 668.4 | 15.39 |
| `-Dcjk-fonts` only | 663.2 | 15.29 |
| `-Dhtml` only | 668.2 | 15.49 |
| both on (default) | 662.6 | 15.45 |

No difference beyond run-to-run noise (under 1%). The first text extraction
of the rich text page takes 5.5 ms instead of 4.8 ms, because the field's
appearance is now laid out.

### Build time

Clean build, empty caches, 4 vCPU:

| | both off | both on |
|---|---:|---:|
| Debug | 16 s | 63 s |
| ReleaseFast | 47 s | 102 s |

Nearly all of the difference is HarfBuzz. Later builds reuse the cache.

## Why both are on by default

The rule applied: turn an option on if it costs a few MB of binary and does
not change memory use on ordinary documents.

- `-Dcjk-fonts`: 3.56 MB of binary, no change in memory or speed on ordinary
  documents, 0.1 to 2.3 MB of font pages when a CJK page needs the font.
  Without it, such pages give wrong text.
- `-Dhtml`: 2.58 MB of stripped binary, no change in the process's own
  memory or in speed, 0.3 to 0.5 MB more binary pages resident. It removes
  the last text difference from PyMuPDF found in PDFs and opens the
  reflowable formats PyMuPDF opens. Its costs outside that rule are the
  longer clean build and the wider set of formats the server accepts, both
  described above; `-Dhtml=false` restores the old behaviour.

## What still differs from PyMuPDF's build

- **Noto fallback fonts are not bundled** (14 MB of font files). In PDFs
  this only matters for text in a non-CJK font that is neither embedded nor
  one of the base 14, which renders with missing glyphs. In reflowable
  documents, text in scripts that Charis SIL and Droid Sans Fallback do not
  cover (Arabic, Hebrew, Devanagari, ...) has the right characters but wraps
  at different places, because the glyph widths come from a different font.
  Latin, Cyrillic, Greek, CJK, Hangul and kana match.
- **Markdown input** needs cmark-gfm, which is not vendored.
- **JavaScript** (form calculations) and **OCR** are not built.

## Licences of the bundled data

Droid Sans Fallback is under the Apache License 2.0, Charis SIL under the SIL
Open Font License 1.1, and the hyphenation patterns (from the tex-hyphen
project) under the per-language licences listed in
`.context/mupdf/resources/hyphen/license`. HarfBuzz is MIT licensed. All of
them are part of the MuPDF source tree and are embedded from there at build
time by `src/embedded_data.zig`; nothing generated is checked in. The
combined binary remains bound by MuPDF's AGPL, as before.
