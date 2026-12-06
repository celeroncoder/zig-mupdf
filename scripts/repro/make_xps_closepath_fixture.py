#!/usr/bin/env python3
"""Generate tests/fixtures/malformed_xps_closepath_loop.xps (KHU-28).

The valid XPS fixture with one byte of its path data changed: `M 10,10 L ...`
becomes `Z 10,10 L ...`, i.e. numbers straight after a close-path command.
Upstream MuPDF 1.28.6 never returns from running that page (text extraction,
rendering, anything that interprets it): xps_parse_abbreviated_geometry()
repeats the previous command for a bare number, and close-path consumes no
number. patches/mupdf/0001-xps-closepath-number-infinite-loop.patch fixes it;
see docs/upstream/xps-closepath-infinite-loop.md.

Usage: python3 scripts/repro/make_xps_closepath_fixture.py [out.xps]
"""
import io
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "tests", "fixtures", "formats", "sample.xps")
OUT = os.path.join(ROOT, "tests", "fixtures", "malformed_xps_closepath_loop.xps")


def main():
    out_path = sys.argv[1] if len(sys.argv) > 1 else OUT
    out = io.BytesIO()
    changed = 0
    with zipfile.ZipFile(SRC) as zin, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zout:
        for name in zin.namelist():
            data = zin.read(name)
            patched = data.replace(b'Data="M 10,10', b'Data="Z 10,10')
            changed += patched != data
            # Fixed timestamp: the fixture is byte-for-byte reproducible.
            zout.writestr(zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0)), patched, zipfile.ZIP_DEFLATED)
    if changed != 1:
        sys.exit("expected exactly one part with the path data, found %d" % changed)
    with open(out_path, "wb") as f:
        f.write(out.getvalue())
    print("wrote %s (%d bytes)" % (out_path, len(out.getvalue())))


if __name__ == "__main__":
    main()
