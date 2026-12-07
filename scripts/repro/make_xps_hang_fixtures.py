#!/usr/bin/env python3
"""Generate the XPS files that stall upstream MuPDF 1.28.6 (KHU-28).

Each is the valid tests/fixtures/formats/sample.xps with only its page part
changed, and about 1.3 KB. Opening them and reading the page size works;
interpreting the page (text extraction, rendering, ...) never returns, or not
within any useful time.

  malformed_xps_closepath_loop.xps        (patches/mupdf/0001)
      `<Path Data="Z 10,10 L ...">`: numbers straight after a close-path
      command (one byte changed: M -> Z). xps_parse_abbreviated_geometry()
      repeats the previous command for a bare number, and close-path consumes
      none. Infinite loop at 100% CPU.

  malformed_xps_glyph_indices_loop.xps    (patches/mupdf/0002)
      `<Glyphs ... UnicodeString="A" Indices="x">`: a character in the glyph
      indices that is neither a digit, `(`, `,` nor `;`. xps_parse_glyphs_imp()
      never moves past it, and adds one glyph to the text object per pass, so
      memory grows without bound as well.

  malformed_xps_gradient_repeats.xps      (patches/mupdf/0003)
      A 2e9 units wide path filled with a 1 unit long repeating gradient:
      xps_draw_linear_gradient() draws one shading per repeat, 2 billion here,
      and overflows its int counters beyond that.

  malformed_xps_tile_grid_overflow.xps    (patches/mupdf/0004)
      A 1e6 x 1e6 path filled with a 1 x 1 tile: xps_parse_tiling_brush()
      multiplies the two tile counts as ints, 1e12 wraps to a negative number,
      "at most one tile" is concluded, and the tile-by-tile loop then runs
      1e12 times.

docs/upstream/ has the reports. Do not run the second file through an
unpatched build without a memory limit.

With --open-issue DIR the script also writes xps_dashed_stroke_huge_curve.xps
there: a dashed stroke whose curve has a control point at 1.6e20, which still
stalls the *renderer* (MuPDF's generic stroker, not the XPS code; see
docs/upstream/stroke-dash-huge-coordinates.md). It is deliberately not a
fixture: tests/fixtures is the fuzz corpus.

Usage: python3 scripts/repro/make_xps_hang_fixtures.py [--open-issue DIR] [outdir]
"""
import io
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "tests", "fixtures", "formats", "sample.xps")
OUT = os.path.join(ROOT, "tests", "fixtures")

PAGE = "p1.fpage"
VALID_PATH = b'<Path Data="M 10,10 L 190,10 190,90 10,90 Z" Fill="#FF0000"/>'

STOPS = (b'<GradientStop Color="#FF0000" Offset="0"/>'
         b'<GradientStop Color="#0000FF" Offset="1"/>')

FIXTURES = {
    "malformed_xps_closepath_loop.xps":
        b'<Path Data="Z 10,10 L 190,10 190,90 10,90 Z" Fill="#FF0000"/>',
    "malformed_xps_glyph_indices_loop.xps":
        b'<Glyphs FontUri="/font.ttf" FontRenderingEmSize="12" OriginX="10" OriginY="20"'
        b' UnicodeString="A" Indices="x" Fill="#000000"/>',
    "malformed_xps_gradient_repeats.xps":
        b'<Path Data="M 0,0 L 2e9,0 2e9,100 Z"><Path.Fill>'
        b'<LinearGradientBrush StartPoint="0,0" EndPoint="1,0" MappingMode="Absolute" SpreadMethod="Repeat">'
        b'<LinearGradientBrush.GradientStops>' + STOPS + b'</LinearGradientBrush.GradientStops>'
        b'</LinearGradientBrush></Path.Fill></Path>',
    "malformed_xps_tile_grid_overflow.xps":
        b'<Path Data="M 0,0 L 1000000,0 1000000,1000000 Z"><Path.Fill>'
        b'<VisualBrush Viewbox="0,0,1,1" Viewport="0,0,1,1" TileMode="Tile"'
        b' ViewboxUnits="Absolute" ViewportUnits="Absolute"><VisualBrush.Visual>'
        b'<Path Data="M 0,0 L 1,0 1,1 Z" Fill="#FF0000"/>'
        b'</VisualBrush.Visual></VisualBrush></Path.Fill></Path>',
}

# Not fixed here: MuPDF's stroker (source/fitz/draw-path.c), render only.
OPEN_ISSUE = {
    "xps_dashed_stroke_huge_curve.xps":
        b'<Path Data="M 0,0 C 0,11397 0,1.6e20 0,0" Stroke="#000000" StrokeThickness="1"'
        b' StrokeDashArray="198 198"/>',
}


def write(outdir, name, element):
    out = io.BytesIO()
    with zipfile.ZipFile(SRC) as zin, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zout:
        for part in zin.namelist():
            data = zin.read(part)
            if part == PAGE:
                if data.count(VALID_PATH) != 1:
                    sys.exit("unexpected page content in %s" % SRC)
                data = data.replace(VALID_PATH, element)
            # Fixed timestamp: the fixtures are byte-for-byte reproducible.
            zout.writestr(zipfile.ZipInfo(part, date_time=(2026, 1, 1, 0, 0, 0)), data, zipfile.ZIP_DEFLATED)
    path = os.path.join(outdir, name)
    with open(path, "wb") as f:
        f.write(out.getvalue())
    print("wrote %s (%d bytes)" % (path, len(out.getvalue())))


def main():
    args = sys.argv[1:]
    if args[:1] == ["--open-issue"]:
        if len(args) < 2:
            sys.exit(__doc__)
        os.makedirs(args[1], exist_ok=True)
        for name, element in OPEN_ISSUE.items():
            write(args[1], name, element)
        args = args[2:]
    outdir = args[0] if args else OUT
    for name, element in FIXTURES.items():
        write(outdir, name, element)


if __name__ == "__main__":
    main()
