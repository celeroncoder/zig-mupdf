#!/usr/bin/env python3
"""Per-phase open/render comparison: zig-mupdf vs PyMuPDF, no HTTP, no PNG.

Phases, timed identically on both sides (see benchmarks/open_render_bench.zig):
  open    open from in-memory bytes + page count
  load    load one page
  render  rasterize the page at --scale to a raw RGB pixmap
  close   drop pixmap, page and document
  total   all of the above

Every round runs each engine in a fresh process (3 warm-up iterations, then -n
timed ones) and reports that process's median. Rounds alternate between the
engines so drift on a noisy machine hits both. The table shows the median of
the per-round medians and their min..max range.

Usage:
    zig build -Doptimize=ReleaseFast
    python3 benchmarks/gen_image_corpus.py            # benchmarks/results/image_heavy.pdf
    python3 benchmarks/open_render_benchmark.py [--pdf ...] [-n 20] [--rounds 5]
"""
import argparse
import hashlib
import json
import os
import statistics
import subprocess
import sys
import time

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
PHASES = ["open", "load", "render", "close", "total"]


def py_worker(pdf, n, page_num, scale):
    """Runs inside a fresh interpreter; prints the same JSON lines as the Zig harness."""
    import pymupdf

    with open(pdf, "rb") as f:
        data = f.read()
    matrix = pymupdf.Matrix(scale, scale)
    clock = time.perf_counter

    def once():
        t0 = clock()
        doc = pymupdf.open(stream=data, filetype="pdf")
        _ = doc.page_count
        t1 = clock()
        page = doc.load_page(page_num)
        t2 = clock()
        pix = page.get_pixmap(matrix=matrix, alpha=False)
        t3 = clock()
        digest = None
        if once.want_digest:
            digest = hashlib.sha256(pix.samples).hexdigest()
            t3b = clock()
        else:
            t3b = t3
        del pix, page
        doc.close()
        t4 = clock()
        ms = [(t1 - t0), (t2 - t1), (t3 - t2), (t4 - t3b), (t4 - t0)]
        return [v * 1000 for v in ms], digest

    once.want_digest = False
    for _ in range(3):
        once()
    samples = [once()[0] for _ in range(n)]
    for i, name in enumerate(PHASES):
        col = sorted(s[i] for s in samples)
        print(json.dumps({"op": name, "iterations": n, "median_ms": round(col[n // 2], 4),
                          "mean_ms": round(statistics.mean(col), 4),
                          "p95_ms": round(col[(n * 95) // 100], 4), "min_ms": round(col[0], 4)}))
    once.want_digest = True
    print(json.dumps({"op": "pixels", "pdf_bytes": len(data), "sha256": once()[1],
                      "pymupdf": pymupdf.__version__, "mupdf": pymupdf.mupdf_version}))


def run(cmd):
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    return {r["op"]: r for r in map(json.loads, out.splitlines())}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pdf", default=os.path.join(ROOT, "benchmarks", "results", "image_heavy.pdf"))
    ap.add_argument("-n", "--iterations", type=int, default=20)
    ap.add_argument("--rounds", type=int, default=5, help="fresh processes per engine")
    ap.add_argument("--page", type=int, default=0)
    ap.add_argument("--scale", type=float, default=2.0)
    ap.add_argument("--zig-bin", action="append", metavar="LABEL=PATH[:copy]",
                    help="harness binary to time; repeatable (default: zig-out/bin/mupdf-open-render-bench)")
    ap.add_argument("--no-python", action="store_true", help="skip the PyMuPDF side")
    ap.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = ap.parse_args()

    if args.worker:
        py_worker(args.pdf, args.iterations, args.page, args.scale)
        return

    tail = [args.pdf, str(args.iterations), str(args.page), str(args.scale)]
    engines = {}
    for spec in args.zig_bin or ["zig-mupdf=" + os.path.join(ROOT, "zig-out", "bin", "mupdf-open-render-bench")]:
        label, path = spec.split("=", 1)
        copy = path.endswith(":copy")
        engines[label] = [path.removesuffix(":copy")] + tail + (["copy"] if copy else [])
    if not args.no_python:
        engines["PyMuPDF"] = [sys.executable, os.path.abspath(__file__), "--worker", "--pdf", args.pdf,
                              "-n", str(args.iterations), "--page", str(args.page), "--scale", str(args.scale)]

    medians = {e: {p: [] for p in PHASES} for e in engines}
    pixels = {}
    for _ in range(args.rounds):
        for name, cmd in engines.items():
            res = run(cmd)
            for p in PHASES:
                medians[name][p].append(res[p]["median_ms"])
            pixels[name] = res["pixels"]

    size_mb = os.path.getsize(args.pdf) / 1e6
    print(f"\n{os.path.basename(args.pdf)} ({size_mb:.1f} MB), page {args.page}, scale {args.scale}, "
          f"{args.rounds} fresh processes x {args.iterations} iterations; ms, median of medians (min..max)\n")
    print("| phase | " + " | ".join(engines) + " |")
    print("|---|" + "---:|" * len(engines))
    summary = {}
    for p in PHASES:
        cells = []
        for e in engines:
            v = medians[e][p]
            summary.setdefault(e, {})[p] = statistics.median(v)
            cells.append(f"{statistics.median(v):.3f} ({min(v):.3f}..{max(v):.3f})")
        print(f"| {p} | " + " | ".join(cells) + " |")
    print()
    for e, px in pixels.items():
        extra = f" (PyMuPDF {px['pymupdf']}, MuPDF {px['mupdf']})" if "mupdf" in px else ""
        print(f"pixels {e}: sha256 {px['sha256'][:16]}{extra}")
    print(json.dumps({"summary": summary}))


if __name__ == "__main__":
    main()
