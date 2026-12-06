#!/usr/bin/env python3
"""Generate tests/fixtures/encrypted.pdf: 3 pages, AES-256, user password "secret".

Used by the batch tests: every worker thread opens its own copy of the
document, so each one has to authenticate.

Needs PyMuPDF (pip install -r benchmarks/requirements.txt).
Usage: python3 scripts/repro/make_encrypted_fixture.py [outfile]
"""
import os
import sys

import pymupdf


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        os.path.dirname(__file__), "..", "..", "tests", "fixtures", "encrypted.pdf")
    doc = pymupdf.open()
    for i in range(3):
        page = doc.new_page()
        page.insert_text((72, 100), f"Secret page {i + 1}", fontsize=24)
    doc.save(out, encryption=pymupdf.PDF_ENCRYPT_AES_256, user_pw="secret", owner_pw="owner",
             garbage=4, deflate=True, no_new_id=True)
    print(f"wrote {out} ({os.path.getsize(out)} bytes)")


if __name__ == "__main__":
    main()
