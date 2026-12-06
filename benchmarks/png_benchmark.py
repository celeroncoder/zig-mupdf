#!/usr/bin/env python3
"""PNG/JPEG encode benchmark for the render pipeline (KHU-8).

Runs zig-out/bin/mupdf-engine-bench in "all" mode on each PDF and prints a
markdown table: full render pipeline (open + load + render + encode) with
MuPDF's PNG encoder, the fast PNG encoder and JPEG q85, plus the encoder
alone on a pre-rendered 2x pixmap and the output size. If pymupdf is
importable, PyMuPDF's render 2x + tobytes("png") is timed for reference.

Usage:
    zig build -Doptimize=ReleaseFast
    python3 benchmarks/make_corpus.py          # text.pdf / images.pdf
    python3 benchmarks/png_benchmark.py [-n 30] [--json out.json] [pdf ...]
"""
import argparse
import json
import os
import subprocess
import time

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
DEFAULT_PDFS = ["examples/example.pdf", "benchmarks/corpus/text.pdf", "benchmarks/corpus/images.pdf"]


def py_render_2x(path, n):
    try:
        import pymupdf
    except ImportError:
        return None
    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.mupdf_display_warnings(False)
    data = open(path, "rb").read()

    def once():
        doc = pymupdf.open(stream=data, filetype="pdf")
        doc.load_page(0).get_pixmap(matrix=pymupdf.Matrix(2, 2)).tobytes("png")
        doc.close()

    for _ in range(3):
        once()
    s = []
    for _ in range(n):
        t = time.perf_counter()
        once()
        s.append((time.perf_counter() - t) * 1000)
    s.sort()
    return s[n // 2]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("pdfs", nargs="*", default=DEFAULT_PDFS)
    ap.add_argument("-n", type=int, default=30)
    ap.add_argument("--zig-bin", default=os.path.join(ROOT, "zig-out", "bin", "mupdf-engine-bench"))
    ap.add_argument("--json")
    args = ap.parse_args()

    results = {}
    for pdf in args.pdfs:
        out = subprocess.run([args.zig_bin, pdf, str(args.n), "0", "all"], check=True,
                             capture_output=True, text=True, cwd=ROOT).stdout
        r = {o["op"]: o for o in map(json.loads, out.strip().splitlines())}
        r["pymupdf_render_2x_png"] = py_render_2x(os.path.join(ROOT, pdf), args.n)
        results[os.path.basename(pdf)] = r

    med = lambda r, k: r[k]["median_ms"]
    print(f"page 0, {args.n} iterations, medians\n")
    print("| PDF | render 2x + PNG (MuPDF) | render 2x + PNG (fast) | speedup | render 1x + PNG (MuPDF) | render 1x + PNG (fast) | speedup | render 2x + JPEG q85 | PyMuPDF render 2x + PNG |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for name, r in results.items():
        py = r["pymupdf_render_2x_png"]
        print(f"| {name} | {med(r,'render_2x_png'):.1f} ms | {med(r,'render_2x_png_fast'):.1f} ms | "
              f"{med(r,'render_2x_png')/med(r,'render_2x_png_fast'):.2f}x | {med(r,'render_1x_png'):.1f} ms | "
              f"{med(r,'render_1x_png_fast'):.1f} ms | {med(r,'render_1x_png')/med(r,'render_1x_png_fast'):.2f}x | "
              f"{med(r,'render_2x_jpeg85'):.1f} ms | {'%.1f ms' % py if py else 'n/a'} |")
    print("\nEncoder only, 2x pixmap:\n")
    print("| PDF | PNG (MuPDF) | PNG (fast) | JPEG q85 | PNG (MuPDF) size | PNG (fast) size | JPEG q85 size |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for name, r in results.items():
        b = lambda k: r[k + "_bytes"]["bytes"]
        print(f"| {name} | {med(r,'encode_2x_png'):.1f} ms | {med(r,'encode_2x_png_fast'):.1f} ms | "
              f"{med(r,'encode_2x_jpeg85'):.1f} ms | {b('encode_2x_png')/1024:.0f} KB | "
              f"{b('encode_2x_png_fast')/1024:.0f} KB ({100*(b('encode_2x_png_fast')/b('encode_2x_png')-1):+.0f}%) | "
              f"{b('encode_2x_jpeg85')/1024:.0f} KB |")
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=2)


if __name__ == "__main__":
    main()
