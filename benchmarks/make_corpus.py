#!/usr/bin/env python3
"""Generate the PNG-encode benchmark corpus (needs pymupdf + numpy + pillow).

  text.pdf    40 pages of dense Base14 textbox paragraphs
  images.pdf  6 pages, each with two photo-like JPEGs (~1600x1200 and ~1200x900)

Usage: python3 benchmarks/make_corpus.py [outdir]   (default: benchmarks/corpus)
Deterministic (fixed seeds), so reruns produce identical PDFs.
"""
import io
import os
import random
import sys

import numpy as np
import pymupdf
from PIL import Image

OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "corpus")
os.makedirs(OUT, exist_ok=True)

WORDS = ("lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore "
         "et dolore magna aliqua enim ad minim veniam quis nostrud exercitation ullamco laboris nisi aliquip "
         "ex ea commodo consequat duis aute irure in reprehenderit voluptate velit esse cillum fugiat nulla").split()


def text_pdf(path):
    rnd = random.Random(1)
    doc = pymupdf.open()
    for _ in range(40):
        page = doc.new_page()  # Letter
        paras = []
        for _ in range(12):
            paras.append(" ".join(rnd.choice(WORDS) for _ in range(rnd.randint(40, 70))).capitalize() + ".")
        page.insert_textbox(page.rect + (36, 36, -36, -36), "\n\n".join(paras), fontname="helv", fontsize=9)
    doc.save(path, garbage=3, deflate=True)


def photo(w, h, seed):
    rng = np.random.default_rng(seed)
    # Smooth gradients + blobs + per-pixel noise: compresses like a photo, not like a flat fill.
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    img = np.zeros((h, w, 3), np.float32)
    for c in range(3):
        img[..., c] = 128 + 60 * np.sin(x / rng.uniform(40, 200) + rng.uniform(0, 6)) * np.cos(y / rng.uniform(40, 200))
    for _ in range(25):
        cx, cy, r = rng.uniform(0, w), rng.uniform(0, h), rng.uniform(30, 250)
        col = rng.uniform(-80, 80, 3)
        img += col * np.exp(-((x - cx) ** 2 + (y - cy) ** 2) / (2 * r * r))[..., None]
    img += rng.normal(0, 18, img.shape)
    buf = io.BytesIO()
    Image.fromarray(np.clip(img, 0, 255).astype(np.uint8)).save(buf, "JPEG", quality=85)
    return buf.getvalue()


def images_pdf(path):
    doc = pymupdf.open()
    for i in range(6):
        page = doc.new_page()
        page.insert_image(pymupdf.Rect(36, 36, 576, 441), stream=photo(1600, 1200, 2 * i))
        page.insert_image(pymupdf.Rect(36, 450, 456, 765), stream=photo(1200, 900, 2 * i + 1))
    doc.save(path, garbage=3, deflate=True)


text_pdf(os.path.join(OUT, "text.pdf"))
images_pdf(os.path.join(OUT, "images.pdf"))
print("wrote", OUT)
