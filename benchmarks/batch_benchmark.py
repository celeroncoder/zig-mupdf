#!/usr/bin/env python3
"""Whole-document batch benchmark: sequential page loop vs mupdf.batch fan-out.

For each configuration a fresh process runs 3 warm-ups + N timed iterations and
reports the median. Every iteration starts from the PDF bytes (open included).

  zig sequential   one context, one document, loadPage + getText / toPixmap loop
  zig batch T      mupdf.batch.textAll / renderAll with max_threads = T
  PyMuPDF          the same loop in-process (one core: the GIL), and PyMuPDF's
                   documented way around it, a multiprocessing pool

Before timing, the script checks that the batch output is byte-identical to
the sequential output for every thread count, on the benchmark PDF, on the
repository fixtures and on a generated dense-text 40-page PDF.

Usage:
    zig build -Doptimize=ReleaseFast
    python3 benchmarks/batch_benchmark.py [--pdf examples/example.pdf] [-n 10] [--threads 1,2,4]

PyMuPDF is optional; without it only the zig rows are produced.
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time

try:
    import pymupdf
except ImportError:  # zig-only run
    pymupdf = None

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
WARMUP = 3


# ---------------------------------------------------------------- zig side

def zig_time(zig_bin, op, pdf, threads, n):
    out = subprocess.run([zig_bin, op, pdf, str(threads), str(n)], check=True,
                         capture_output=True, text=True, cwd=ROOT).stdout
    return json.loads(out)


def zig_dump(zig_bin, pdf, threads):
    return subprocess.run([zig_bin, "dump", pdf, str(threads)], check=True,
                          capture_output=True, cwd=ROOT).stdout


def check_identical(zig_bin, pdf, thread_counts):
    """Batch text must equal sequential text byte for byte. Returns (sha, bytes)."""
    ref = zig_dump(zig_bin, pdf, 0)
    for t in thread_counts:
        got = zig_dump(zig_bin, pdf, t)
        if got != ref:
            sys.exit(f"MISMATCH: {pdf} with {t} thread(s) differs from sequential extraction")
    return hashlib.sha256(ref).hexdigest()[:16], len(ref)


def make_dense_pdf(path, pages=40):
    doc = pymupdf.open()
    for p in range(pages):
        page = doc.new_page()
        lines = [f"Page {p + 1} line {i + 1}: the quick brown fox jumps over the lazy dog 0123456789"
                 for i in range(60)]
        page.insert_textbox(pymupdf.Rect(36, 36, 576, 756), "\n".join(lines), fontsize=8)
    doc.save(path)


# ------------------------------------------------------------- python side

def py_text_seq(data, _path, _procs):
    doc = pymupdf.open(stream=data, filetype="pdf")
    for page in doc:
        page.get_text("text")
    doc.close()


def py_render_seq(data, _path, _procs):
    doc = pymupdf.open(stream=data, filetype="pdf")
    for page in doc:
        page.get_pixmap()
    doc.close()


def _mp_text(job):
    path, idx, procs = job
    doc = pymupdf.open(path)
    out = [(n, doc.load_page(n).get_text("text")) for n in range(idx, doc.page_count, procs)]
    doc.close()
    return out


def _mp_collect(pool, path, procs):
    pages = {}
    for chunk in pool.map(_mp_text, [(path, i, procs) for i in range(procs)]):
        pages.update(chunk)
    return [pages[n] for n in sorted(pages)]


def py_text_mp_cold(_data, path, procs):
    """A new process pool for every call, as a one-shot library call would."""
    import multiprocessing
    with multiprocessing.Pool(procs) as pool:
        _mp_collect(pool, path, procs)


_POOL = None


def py_text_mp_warm(_data, path, procs):
    """A pool that already exists, as a long-running service would keep."""
    global _POOL
    if _POOL is None:
        import multiprocessing
        _POOL = multiprocessing.Pool(procs)
    _mp_collect(_POOL, path, procs)


PY_MODES = {
    "py-text-seq": py_text_seq,
    "py-render-seq": py_render_seq,
    "py-text-mp-cold": py_text_mp_cold,
    "py-text-mp-warm": py_text_mp_warm,
}


def child(mode, pdf, procs, n):
    """Runs in a fresh interpreter: time one PyMuPDF configuration."""
    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.mupdf_display_warnings(False)
    data = open(pdf, "rb").read()
    fn = PY_MODES[mode]
    for _ in range(WARMUP):
        fn(data, pdf, procs)
    samples = []
    for _ in range(n):
        t0 = time.perf_counter()
        fn(data, pdf, procs)
        samples.append((time.perf_counter() - t0) * 1000)
    samples.sort()
    print(json.dumps({"op": mode, "threads": procs, "iterations": n,
                      "median_ms": round(samples[n // 2], 3), "min_ms": round(samples[0], 3),
                      "max_ms": round(samples[-1], 3)}))


def py_time(mode, pdf, procs, n):
    out = subprocess.run([sys.executable, os.path.abspath(__file__), "--child", mode, "--pdf", pdf,
                          "--procs", str(procs), "-n", str(n)],
                         check=True, capture_output=True, text=True, cwd=ROOT).stdout
    return json.loads(out.strip().splitlines()[-1])


# -------------------------------------------------------------------- main

def row(label, r, base):
    speed = f"{base / r['median_ms']:.2f}x" if base else ""
    print(f"  {label:<34} {r['median_ms']:>9.1f} ms   min {r['min_ms']:>8.1f}   max {r['max_ms']:>8.1f}   {speed}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pdf", default=os.path.join(ROOT, "examples", "example.pdf"))
    ap.add_argument("-n", type=int, default=10, help="timed iterations per configuration (after 3 warm-ups)")
    ap.add_argument("--threads", default=None, help="comma-separated thread counts (default: 1,2,..,CPU count)")
    ap.add_argument("--zig-bin", default=os.path.join(ROOT, "zig-out", "bin", "mupdf-batch-bench"))
    ap.add_argument("--json", help="write results to this file")
    ap.add_argument("--child", choices=sorted(PY_MODES), help=argparse.SUPPRESS)
    ap.add_argument("--procs", type=int, default=1, help=argparse.SUPPRESS)
    args = ap.parse_args()

    if args.child:
        return child(args.child, args.pdf, args.procs, args.n)

    cpus = os.cpu_count() or 1
    if args.threads:
        threads = [int(t) for t in args.threads.split(",")]
    else:
        threads = sorted({1, 2, cpus} | ({4} if cpus >= 4 else set()))
    results = {"pdf": os.path.basename(args.pdf), "cpus": cpus, "iterations": args.n, "identical": {}, "runs": []}

    # 1. Correctness: parallel output == sequential output.
    check_threads = sorted(set(threads) | {3, 8})
    corpus = [args.pdf] + [os.path.join(ROOT, "tests", "fixtures", f)
                           for f in ("multipage.pdf", "text_sample.pdf", "sample.pdf", "image_sample.pdf")]
    with tempfile.TemporaryDirectory() as tmp:
        if pymupdf:
            dense = os.path.join(tmp, "dense_40_pages.pdf")
            make_dense_pdf(dense)
            corpus.append(dense)
        print(f"Byte-identical check (sequential vs batch with {check_threads} threads):")
        for pdf in corpus:
            sha, size = check_identical(args.zig_bin, pdf, check_threads)
            results["identical"][os.path.basename(pdf)] = {"sha256_16": sha, "bytes": size}
            print(f"  {os.path.basename(pdf):<24} identical  ({size} bytes, sha256 {sha})")

    # 2. Timing.
    def record(label, r, base=None):
        results["runs"].append(dict(r, label=label))
        row(label, r, base)

    print(f"\nAll-pages timing on {os.path.basename(args.pdf)}: {cpus} CPUs, median of {args.n} after {WARMUP} warm-ups, fresh process each")
    for op, title in (("text", "text"), ("render", "render 1x, no PNG")):
        print(f" {title}")
        seq = zig_time(args.zig_bin, op, args.pdf, 0, args.n)
        record(f"zig sequential {op}", seq)
        for t in threads:
            record(f"zig batch {op}, {t} thread{'s' if t > 1 else ''}", zig_time(args.zig_bin, op, args.pdf, t, args.n), seq["median_ms"])
        if pymupdf:
            record(f"PyMuPDF sequential {op}", py_time(f"py-{op}-seq", args.pdf, 1, args.n), seq["median_ms"])
            if op == "text":
                for t in [t for t in threads if t > 1]:
                    record(f"PyMuPDF multiprocessing, {t} procs, new pool", py_time("py-text-mp-cold", args.pdf, t, args.n), seq["median_ms"])
                    record(f"PyMuPDF multiprocessing, {t} procs, warm pool", py_time("py-text-mp-warm", args.pdf, t, args.n), seq["median_ms"])

    if pymupdf:
        results["pymupdf_version"] = pymupdf.VersionBind
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=2)


if __name__ == "__main__":
    main()
