#!/usr/bin/env python3
"""Generate the image-heavy benchmark PDF used by open_render_bench.

6 pages; each page carries one 1600x1200 and one 1200x900 JPEG (progressive,
as written by PyMuPDF's encoder) with
photo-like content (smooth colour fields plus sensor-style noise), so the
JPEGs do not collapse to a few kilobytes. The result is ~6.9 MB.

Deterministic: the same seed always yields the same file.

Usage:
    python3 benchmarks/gen_image_corpus.py [out.pdf] [--pages 6] [--quality 90]
    python3 benchmarks/gen_image_corpus.py big.pdf --pad-mb 50   # ~50 MB synthetic file

`--pad-mb` appends incompressible padding inside an unreferenced stream object
until the file reaches the requested size. It sizes the open-from-memory cost
for large uploads without changing what a page render does.
"""
import argparse

import numpy as np
import pymupdf


def photo(rng, w, h):
    """An RGB uint8 image that looks like a photo to a JPEG encoder."""
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    out = np.empty((h, w, 3), dtype=np.float32)
    for ch in range(3):
        acc = np.zeros((h, w), dtype=np.float32)
        for _ in range(6):  # a few low-frequency waves: smooth colour fields
            fx, fy = rng.uniform(0.002, 0.02, 2)
            acc += rng.uniform(20, 45) * np.sin(x * fx + y * fy + rng.uniform(0, 6.28))
        out[..., ch] = 128 + acc
    out += rng.normal(0, 8.5, (h, w, 1)).astype(np.float32)  # luma noise
    out += rng.normal(0, 3, (h, w, 3)).astype(np.float32)  # chroma noise
    return np.clip(out, 0, 255).astype(np.uint8)


def jpeg(rng, w, h, quality):
    samples = photo(rng, w, h)
    pix = pymupdf.Pixmap(pymupdf.csRGB, w, h, samples.tobytes(), False)
    return pix.tobytes("jpeg", jpg_quality=quality)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out", nargs="?", default="benchmarks/results/image_heavy.pdf")
    ap.add_argument("--pages", type=int, default=6)
    ap.add_argument("--quality", type=int, default=90)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--pad-mb", type=float, default=0, help="pad the file to about this many MB")
    args = ap.parse_args()

    rng = np.random.default_rng(args.seed)
    doc = pymupdf.open()
    for _ in range(args.pages):
        page = doc.new_page(width=612, height=792)
        page.insert_image(pymupdf.Rect(36, 36, 576, 441), stream=jpeg(rng, 1600, 1200, args.quality))
        page.insert_image(pymupdf.Rect(126, 468, 486, 738), stream=jpeg(rng, 1200, 900, args.quality))
    data = doc.tobytes(garbage=0, deflate=False)
    doc.close()

    if args.pad_mb:
        pad = int(args.pad_mb * 1e6) - len(data)
        if pad > 0:
            doc = pymupdf.open(stream=data, filetype="pdf")
            xref = doc.get_new_xref()
            doc.update_object(xref, "<<>>")
            doc.update_stream(xref, rng.bytes(pad), new=True, compress=False)
            data = doc.tobytes(garbage=0, deflate=False)
            doc.close()

    with open(args.out, "wb") as f:
        f.write(data)
    print(f"{args.out}: {len(data) / 1e6:.2f} MB, {args.pages} pages")


if __name__ == "__main__":
    main()
