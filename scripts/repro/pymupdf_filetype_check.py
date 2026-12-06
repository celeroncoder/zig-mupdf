#!/usr/bin/env python3
"""What does PyMuPDF open when the caller says the bytes are a PDF? (KHU-28)

Opens every file in tests/fixtures/formats (and one real PDF) the two ways a
service would: `pymupdf.open("pdf", data)` and
`pymupdf.open(stream=data, filetype="pdf")`, and prints what came back.

Result with PyMuPDF 2.2 / MuPDF 1.28.6: `filetype` is only a hint. MuPDF picks
the handler from the content, so XPS, SVG, EPUB, FB2, HTML, DOCX, CBZ and PNG
all open, with `is_pdf == False`. See docs/MIGRATION.md "PDF-only uploads".

Usage: python3 scripts/repro/pymupdf_filetype_check.py [repo_root]
"""
import glob
import os
import sys

import pymupdf
pymupdf.TOOLS.mupdf_display_errors(False)
print("PyMuPDF", pymupdf.__version__, "MuPDF", pymupdf.mupdf_version)
root = sys.argv[1] if len(sys.argv) > 1 else "."
files = sorted(glob.glob(os.path.join(root, "tests/fixtures/formats/*"))) + [os.path.join(root, "tests/fixtures/sample.pdf")]
print("%-14s | %-34s | %-34s" % ("file", 'open("pdf", bytes)', 'open(stream=bytes, filetype="pdf")'))
for f in files:
    data = open(f, "rb").read()
    row = []
    for kw in (dict(filename="pdf", stream=data), dict(stream=data, filetype="pdf")):
        try:
            d = pymupdf.open(**kw)
            row.append("opens: is_pdf=%s format=%r pages=%d" % (d.is_pdf, d.metadata.get("format"), d.page_count))
        except Exception as e:
            row.append("%s: %s" % (type(e).__name__, e))
    print("%-14s | %-34s | %-34s" % (os.path.basename(f), row[0], row[1]))
