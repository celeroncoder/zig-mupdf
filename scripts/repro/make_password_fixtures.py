#!/usr/bin/env python3
"""Generate the KHU-26 password fixtures in tests/fixtures/:

  password_plain.pdf   images_mixed.pdf plus a line of text on every page
  password_aes256.pdf  the same file, AES-256, user "user-pw", owner "owner-pw"
  password_rc4.pdf     the same file, RC4-128, same passwords

The encrypted copies are saved without garbage collection, so every object
keeps its xref and the tests can compare extractImage(xref) one to one with
the plain file.

Needs PyMuPDF (pip install -r benchmarks/requirements.txt).
Usage: python3 scripts/repro/make_password_fixtures.py [outdir]
"""
import os
import sys

import pymupdf

USER_PW = "user-pw"
OWNER_PW = "owner-pw"


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    fixtures = os.path.join(here, "..", "..", "tests", "fixtures")
    out_dir = sys.argv[1] if len(sys.argv) > 1 else fixtures

    doc = pymupdf.open(os.path.join(fixtures, "images_mixed.pdf"))
    for page in doc:
        page.insert_text((36, 36), f"Encrypted fixture page {page.number + 1}", fontsize=14)
    plain = os.path.join(out_dir, "password_plain.pdf")
    doc.save(plain, no_new_id=True)

    for name, method in (("password_aes256.pdf", pymupdf.PDF_ENCRYPT_AES_256),
                         ("password_rc4.pdf", pymupdf.PDF_ENCRYPT_RC4_128)):
        src = pymupdf.open(plain)
        out = os.path.join(out_dir, name)
        src.save(out, encryption=method, user_pw=USER_PW, owner_pw=OWNER_PW, no_new_id=True)
        print(f"wrote {out} ({os.path.getsize(out)} bytes)")
    print(f"wrote {plain} ({os.path.getsize(plain)} bytes)")


if __name__ == "__main__":
    main()
