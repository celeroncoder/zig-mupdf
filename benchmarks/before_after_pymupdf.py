#!/usr/bin/env python3
"""PyMuPDF side of the before/after benchmark (mirror of before_after_bench.zig).

Same ops, flags and JSON output, so benchmarks/before_after.py can put the
PyMuPDF numbers in a third column:

    python3 benchmarks/before_after_pymupdf.py <op> <pdf> [--iters N] [--page N]
        [--scale S] [--needle WORD] [--threads T] [--encode none|png] [--pool warm|new]

`batch_text` / `batch_render` with --threads T > 0 use a multiprocessing pool of
T processes (PyMuPDF's documented way around the GIL): each worker opens the
bytes and takes every T-th page, and the results are pickled back. `--pool warm`
(default) creates the pool before timing; `--pool new` creates it inside every
timed call. CPU and peak RSS then include the pool processes.
"""
import argparse
import hashlib
import json
import multiprocessing as mp
import os
import resource
import time

import pymupdf

TICK_MS = 1000.0 / os.sysconf("SC_CLK_TCK")


def cpu_ms():
    ru = resource.getrusage(resource.RUSAGE_SELF)
    return (ru.ru_utime + ru.ru_stime) * 1000.0


def proc_cpu_ms(pid):
    with open(f"/proc/{pid}/stat") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) * TICK_MS


def proc_hwm_kb(pid):
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmHWM:"):
                return int(line.split()[1])
    return 0


_DATA = None


def _init(data):
    global _DATA
    _DATA = data
    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.mupdf_display_warnings(False)


def _worker(args):
    op, k, n = args
    doc = pymupdf.open(stream=_DATA, filetype="pdf")
    out = []
    for i in range(k, doc.page_count, n):
        page = doc[i]
        if op == "batch_text":
            out.append((i, page.get_text()))
        else:
            out.append((i, page.get_pixmap(matrix=pymupdf.Matrix(1, 1)).samples))
    doc.close()
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("op")
    ap.add_argument("pdf")
    ap.add_argument("--iters", type=int, default=20)
    ap.add_argument("--page", type=int, default=0)
    ap.add_argument("--scale", type=float, default=2.0)
    ap.add_argument("--needle", default="the")
    ap.add_argument("--threads", type=int, default=0)
    ap.add_argument("--encode", default="png", choices=["none", "png", "fast"])
    ap.add_argument("--pool", default="warm", choices=["warm", "new"])
    a = ap.parse_args()

    if a.op == "render" and a.encode == "fast":
        print(json.dumps({"op": a.op, "unsupported": True}))
        return

    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.mupdf_display_warnings(False)
    data = open(a.pdf, "rb").read()
    mat = pymupdf.Matrix(a.scale, a.scale)

    if a.op == "hash":
        doc = pymupdf.open(stream=data, filetype="pdf")
        for i, page in enumerate(doc):
            pix = page.get_pixmap(matrix=mat)
            print(json.dumps({"page": i, "w": pix.width, "h": pix.height, "n": pix.n,
                              "sha256": hashlib.sha256(pix.samples).hexdigest()}))
        return

    pre = pymupdf.open(stream=data, filetype="pdf") if a.op in ("text_page", "search") else None
    pool = None
    if a.op in ("batch_text", "batch_render") and a.threads > 0 and a.pool == "warm":
        pool = mp.get_context("fork").Pool(a.threads, initializer=_init, initargs=(data,))
        pool.map(_worker, [("batch_text", 0, 10**9)] * a.threads)  # start every worker

    def once():
        t0 = time.perf_counter()
        if a.op == "open":
            doc = pymupdf.open(stream=data, filetype="pdf")
            _ = doc.page_count
            doc.close()
            return (time.perf_counter() - t0) * 1e3, 0, 0, 0
        if a.op == "text_page":
            t = pre[a.page].get_text()
            return (time.perf_counter() - t0) * 1e3, 0, 0, len(t.encode())
        if a.op == "text_all" or (a.op == "batch_text" and a.threads == 0):
            doc = pymupdf.open(stream=data, filetype="pdf")
            n = sum(len(p.get_text().encode()) for p in doc)
            doc.close()
            return (time.perf_counter() - t0) * 1e3, 0, 0, n
        if a.op == "batch_render" and a.threads == 0:
            doc = pymupdf.open(stream=data, filetype="pdf")
            n = 0
            for p in doc:
                pix = p.get_pixmap(matrix=pymupdf.Matrix(1, 1))
                n += pix.stride * pix.height
            doc.close()
            return (time.perf_counter() - t0) * 1e3, 0, 0, n
        if a.op in ("batch_text", "batch_render"):
            jobs = [(a.op, k, a.threads) for k in range(a.threads)]
            if pool is None:
                with mp.get_context("fork").Pool(a.threads, initializer=_init, initargs=(data,)) as p:
                    parts = p.map(_worker, jobs)
            else:
                parts = pool.map(_worker, jobs)
            res = sorted(x for part in parts for x in part)
            n = sum(len(v.encode()) if isinstance(v, str) else len(v) for _, v in res)
            return (time.perf_counter() - t0) * 1e3, 0, 0, n
        if a.op == "search":
            hits = 0
            for p in pre:
                hits += len(p.search_for(a.needle))
            return (time.perf_counter() - t0) * 1e3, 0, 0, hits
        if a.op == "render":
            doc = pymupdf.open(stream=data, filetype="pdf")
            t0 = time.perf_counter()
            pix = doc[a.page].get_pixmap(matrix=mat)
            t1 = time.perf_counter()
            n = pix.stride * pix.height
            if a.encode == "png":
                n = len(pix.tobytes("png"))
            t2 = time.perf_counter()
            del pix
            doc.close()
            return (t2 - t0) * 1e3, (t1 - t0) * 1e3, (t2 - t1) * 1e3, n
        raise SystemExit(f"unknown op {a.op}")

    _init(data)
    for _ in range(3):
        once()
    kids = [p.pid for p in pool._pool] if pool else []
    c0 = cpu_ms() + sum(proc_cpu_ms(k) for k in kids)
    totals, renders, encodes, nbytes = [], [], [], 0
    for _ in range(a.iters):
        t, r, e, nbytes = once()
        totals.append(t)
        renders.append(r)
        encodes.append(e)
    c1 = cpu_ms() + sum(proc_cpu_ms(k) for k in kids)
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss + sum(proc_hwm_kb(k) for k in kids)
    cpu = (c1 - c0) / a.iters
    if pool is None and a.op in ("batch_text", "batch_render") and a.threads > 0:
        cpu = float("nan")  # short-lived pool processes are not measured
    if pool:
        pool.terminate()
    totals.sort(), renders.sort(), encodes.sort()
    n = a.iters
    print(json.dumps({
        "op": a.op, "iterations": n, "median_ms": round(totals[n // 2], 4), "min_ms": round(totals[0], 4),
        "max_ms": round(totals[-1], 4), "p95_ms": round(totals[(n * 95) // 100], 4),
        "render_ms": round(renders[n // 2], 4), "encode_ms": round(encodes[n // 2], 4),
        "cpu_ms": None if cpu != cpu else round(cpu, 4), "maxrss_kb": rss, "bytes": nbytes, "pdf_bytes": len(data),
    }))


if __name__ == "__main__":
    main()
