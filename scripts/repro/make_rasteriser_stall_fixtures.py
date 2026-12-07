#!/usr/bin/env python3
"""Generate tests/fixtures/slow/stroke_*.pdf (KHU-28).

Small, valid PDFs that stall the *renderer* of upstream MuPDF 1.28.6. Nothing
else is affected: text extraction and the other page operations do not
rasterise strokes. The time goes into one fz_stroke_path() call, where MuPDF
does not poll its cookie, so a processing deadline cannot interrupt it.

  stroke_dash_huge_line.pdf       (patches/mupdf/0005)
      A dashed line to y = 9e18. fz_dash_lineto() subtracts whole dash
      periods from the off-screen length with `tail -= n * dash_total`, which
      is inexact at that size and leaves about 1e9 periods behind; a loop
      then walks them one dash at a time. Scale the page by `cm` and it is
      effectively infinite.

  stroke_dash_squashed_axis.pdf   (patches/mupdf/0005)
      `0.000000001 0 0 1 0 0 cm`, then a dashed horizontal line. The dash
      length is only checked against the largest expansion of the transform,
      so 1e11 dashes of 1e-9 px each are walked across the visible part of
      the line, adding edges as they go: unbounded time and memory.

  stroke_round_join_huge_width.pdf (patches/mupdf/0006)
      `9000000000000000000 w 1 j`: fz_add_arc() flattens each round join into
      a number of segments proportional to the square root of the line width,
      3e9 here.

They live in tests/fixtures/slow, not tests/fixtures, because the fuzz loop
uses every file directly in tests/fixtures as corpus.

Usage: python3 scripts/repro/make_rasteriser_stall_fixtures.py [outdir]
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "tests", "fixtures", "slow")

FIXTURES = {
    "stroke_dash_huge_line.pdf":
        b"[198 198] 0 d 1 w 0 0 m 0 9000000000000000000 l S",
    "stroke_dash_squashed_axis.pdf":
        b"0.000000001 0 0 1 0 0 cm [1 1] 0 d 1 w 0 50 m 100000000000 50 l S",
    "stroke_round_join_huge_width.pdf":
        b"9000000000000000000 w 1 j 0 0 m 100 50 l 200 0 l S",
}


def pdf(content):
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << >> >>",
        b"<< /Length %d >>\nstream\n" % len(content) + content + b"\nendstream",
    ]
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objs, start=1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    for off in offsets:
        out += b"%010d 00000 n \n" % off
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)
    return bytes(out)


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else OUT
    os.makedirs(outdir, exist_ok=True)
    for name, content in FIXTURES.items():
        path = os.path.join(outdir, name)
        with open(path, "wb") as f:
            f.write(pdf(content))
        print("wrote %s (%d bytes)" % (path, os.path.getsize(path)))


if __name__ == "__main__":
    main()
