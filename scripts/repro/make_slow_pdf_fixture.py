#!/usr/bin/env python3
"""Generate tests/fixtures/slow/nested_forms.pdf (KHU-28).

A 5 KB, perfectly valid PDF in which each of the four pages takes practically
forever to interpret: the page draws a form XObject 40 times, which draws the next one 40
times, and so on for 9 levels; the innermost form shows a word and strokes a
line. That is 40^9 (2.6e14) leaf forms. There is no cycle, so MuPDF's cycle
check does not stop it, and each text extraction also allocates memory for
every word it meets.

It is the test input for the processing deadline (mupdf.CancelToken /
mupdf.Watchdog, the server's --process-timeout-ms): MuPDF polls its cookie
between content-stream operators, so the run stops within microseconds of the
deadline.

The fixture lives in its own directory because the fuzz loop treats every file
directly in tests/fixtures as corpus.

Usage: python3 scripts/repro/make_slow_pdf_fixture.py [out.pdf]
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "tests", "fixtures", "slow", "nested_forms.pdf")

LEVELS = 9
PAGES = 4  # identical, so a batch can be stuck on several threads at once
FANOUT = 40
LEAF = b"BT /F1 12 Tf 72 700 Td (bomb) Tj ET 10 10 m 200 200 l S"


def stream(dict_body, data):
    return b"<< " + dict_body + b" /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"


def main():
    out_path = sys.argv[1] if len(sys.argv) > 1 else OUT
    contents = 2 + PAGES + 1
    font = contents + 1
    first_form = font + 1  # object number of level 0 (the leaf)
    page = (b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents %d 0 R"
            b" /Resources << /XObject << /X %d 0 R >> >> >>" % (contents, first_form + LEVELS - 1))
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [" + b" ".join(b"%d 0 R" % (3 + i) for i in range(PAGES)) + b"] /Count %d >>" % PAGES,
    ]
    objs += [page] * PAGES
    objs += [
        stream(b"", b"/X Do\n" * FANOUT),
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    for level in range(LEVELS):
        head = b"/Type /XObject /Subtype /Form /BBox [0 0 612 792]"
        if level == 0:
            objs.append(stream(head + b" /Resources << /Font << /F1 %d 0 R >> >>" % font, LEAF))
        else:
            res = b" /Resources << /XObject << /X %d 0 R >> >>" % (first_form + level - 1)
            objs.append(stream(head + res, b"/X Do\n" * FANOUT))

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

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(out)
    print("wrote %s (%d bytes)" % (out_path, len(out)))


if __name__ == "__main__":
    main()
