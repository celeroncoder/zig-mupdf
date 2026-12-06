#!/usr/bin/env python3
"""Before/after library benchmark driver: two zig-mupdf builds plus PyMuPDF.

Builds each commit's `mupdf-before-after-bench` (benchmarks/before_after_bench.zig,
which compiles against old commits too) in its own worktree, then runs every job
in a fresh process per implementation, alternating the order every round, and
reports the median of the per-process medians.

    git worktree add --detach ../before 938da453 && (cd ../before && git submodule update --init --recursive .context/mupdf)
    # copy before_after_bench.zig + the bench-before-after build step into the old worktree, then
    (cd ../before && zig build -Doptimize=ReleaseFast); zig build -Doptimize=ReleaseFast
    python3 benchmarks/make_corpus.py /tmp/corpus && python3 benchmarks/gen_image_corpus.py /tmp/corpus/image_heavy.pdf
    cp examples/example.pdf /tmp/corpus/
    python3 benchmarks/before_after.py --before ../before --after . --corpus /tmp/corpus \
        --rounds 5 --json benchmarks/results/before_after_lib.json

Also checks that every page of example.pdf (and the corpus files) renders to the
same pixels on both builds and on PyMuPDF (SHA-256 of the 2x pixmap samples).
"""
import argparse
import json
import os
import platform
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PY_BENCH = os.path.join(HERE, "before_after_pymupdf.py")

# (key, op, pdf, extra args). Iteration counts keep one process at a few seconds.
JOBS = [
    ("open/text.pdf (86 KB)", "open", "text.pdf", ["--iters", "60"]),
    ("open/example.pdf (1.3 MB)", "open", "example.pdf", ["--iters", "60"]),
    ("open/image_heavy.pdf (6.9 MB)", "open", "image_heavy.pdf", ["--iters", "60"]),
    ("text_page/example.pdf p0", "text_page", "example.pdf", ["--iters", "40", "--page", "0"]),
    ("text_page/example.pdf p35", "text_page", "example.pdf", ["--iters", "40", "--page", "35"]),
    ("text_page/text.pdf p0", "text_page", "text.pdf", ["--iters", "40", "--page", "0"]),
    ("text_all/example.pdf (72 pages)", "text_all", "example.pdf", ["--iters", "7"]),
    ("text_all/text.pdf (40 pages)", "text_all", "text.pdf", ["--iters", "10"]),
    ("search/example.pdf 'the' (72 pages)", "search", "example.pdf", ["--iters", "5", "--needle", "the"]),
    ("search/text.pdf 'dolor' (40 pages)", "search", "text.pdf", ["--iters", "8", "--needle", "dolor"]),
]
for name, pdf in (("text", "text.pdf"), ("mixed", "example.pdf"), ("photo", "images.pdf")):
    for enc in ("png", "fast"):
        JOBS.append((f"render2x_{enc}/{name}", "render", pdf, ["--iters", "15", "--encode", enc]))
JOBS += [
    ("render2x_raw/image_heavy p0", "render", "image_heavy.pdf", ["--iters", "15", "--encode", "none"]),
    ("render2x_png/image_heavy p0", "render", "image_heavy.pdf", ["--iters", "15", "--encode", "png"]),
    ("render2x_fast/image_heavy p0", "render", "image_heavy.pdf", ["--iters", "15", "--encode", "fast"]),
    ("render2x_raw/mixed p0", "render", "example.pdf", ["--iters", "15", "--encode", "none"]),
    ("render2x_raw/mixed p10", "render", "example.pdf", ["--iters", "15", "--encode", "none", "--page", "10"]),
    ("render2x_raw/text p0", "render", "text.pdf", ["--iters", "15", "--encode", "none"]),
]
for t in (0, 1, 2):
    JOBS.append((f"batch_text/threads={t}", "batch_text", "example.pdf", ["--iters", "7", "--threads", str(t)]))
JOBS.append(("batch_text/threads=2 new-pool", "batch_text", "example.pdf",
             ["--iters", "7", "--threads", "2", "--pool", "new"]))
for t in (0, 2):
    JOBS.append((f"batch_render/threads={t}", "batch_render", "example.pdf", ["--iters", "5", "--threads", str(t)]))


def cpu_model():
    return next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?")


def run(cmd):
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
    if out.returncode != 0:
        return {"error": out.stderr.strip()[-400:]}
    return json.loads(out.stdout.strip().splitlines()[-1])


def impl_cmd(impl, builds, py):
    if impl == "pymupdf":
        return [py, PY_BENCH]
    return [os.path.join(builds[impl], "zig-out", "bin", "mupdf-before-after-bench")]


def job_cmd(impl, builds, py, op, pdf, extra):
    if impl != "pymupdf" and "--pool" in extra:
        return None  # pool flavours only exist for PyMuPDF
    return impl_cmd(impl, builds, py) + [op, pdf] + extra


def hashes(impl, builds, py, pdf, scale="2"):
    cmd = impl_cmd(impl, builds, py) + ["hash", pdf, "--scale", scale]
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=900, check=True)
    return [json.loads(line) for line in out.stdout.splitlines() if line.strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--before", required=True)
    ap.add_argument("--after", required=True)
    ap.add_argument("--corpus", required=True)
    ap.add_argument("--python", default=sys.executable)
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--only", default="", help="substring filter on job keys")
    ap.add_argument("--json", default="")
    ap.add_argument("--cpus", default="0,1", help="pin every benchmark process to these CPUs ('' = no pinning)")
    a = ap.parse_args()
    if a.cpus:
        os.sched_setaffinity(0, {int(c) for c in a.cpus.split(",")})  # inherited by every child
    builds = {"before": os.path.abspath(a.before), "after": os.path.abspath(a.after)}
    impls = ["before", "after", "pymupdf"]
    jobs = [j for j in JOBS if a.only in j[0]]

    raw = {j[0]: {i: [] for i in impls} for j in jobs}
    t_start = time.time()
    for r in range(a.rounds):
        order = impls[r % 3:] + impls[:r % 3]
        for key, op, pdf, extra in jobs:
            for impl in order:
                cmd = job_cmd(impl, builds, a.python, op, os.path.join(a.corpus, pdf), extra)
                if cmd is None:
                    continue
                res = run(cmd)
                res["nproc"] = os.cpu_count()
                res["cpu_model"] = cpu_model()
                raw[key][impl].append(res)
        print(f"round {r + 1}/{a.rounds} done ({time.time() - t_start:.0f} s)", file=sys.stderr, flush=True)

    summary = {}
    for key, _, _, _ in jobs:
        summary[key] = {}
        for impl in impls:
            rs = [x for x in raw[key][impl] if "median_ms" in x]
            if not rs:
                unsup = any(x.get("unsupported") for x in raw[key][impl])
                summary[key][impl] = {"unsupported": True} if unsup else None
                continue
            med = lambda f: statistics.median(x[f] for x in rs if x.get(f) is not None) if any(x.get(f) is not None for x in rs) else None
            summary[key][impl] = {
                "median_ms": med("median_ms"),
                "min_ms": min(x["median_ms"] for x in rs),
                "max_ms": max(x["median_ms"] for x in rs),
                "render_ms": med("render_ms"),
                "encode_ms": med("encode_ms"),
                "cpu_ms": med("cpu_ms"),
                "maxrss_kb": med("maxrss_kb"),
                "bytes": rs[-1]["bytes"],
                "processes": len(rs),
            }

    # Pixel identity, 2x, every page.
    pixels = {}
    for pdf in ("example.pdf", "text.pdf", "images.pdf", "image_heavy.pdf"):
        p = os.path.join(a.corpus, pdf)
        h = {impl: hashes(impl, builds, a.python, p) for impl in impls}
        n = len(h["after"])
        pixels[pdf] = {
            "pages": n,
            "before_eq_after": sum(1 for x, y in zip(h["before"], h["after"]) if x == y),
            "after_eq_pymupdf": sum(1 for x, y in zip(h["after"], h["pymupdf"]) if x == y),
            "diff_pages_before_after": [x["page"] for x, y in zip(h["before"], h["after"]) if x != y],
            "diff_pages_after_pymupdf": [x["page"] for x, y in zip(h["after"], h["pymupdf"]) if x != y],
        }

    pymupdf_version = subprocess.run([a.python, "-c", "import pymupdf;print(pymupdf.__version__, pymupdf.mupdf_version)"],
                                     capture_output=True, text=True).stdout.strip()
    meta = {
        "date": time.strftime("%Y-%m-%d %H:%M"),
        "cpu": cpu_model(),
        "pinned_cpus": a.cpus,
        "cpu_models_seen": sorted({x.get("cpu_model", "?") for v in raw.values() for rs in v.values() for x in rs}),
        "nproc": os.cpu_count(),
        "kernel": platform.release(),
        "rounds": a.rounds,
        "pymupdf": pymupdf_version,
        "builds": {k: subprocess.run(["git", "-C", v, "rev-parse", "--short=8", "HEAD"], capture_output=True, text=True).stdout.strip() for k, v in builds.items()},
        "mupdf": {k: subprocess.run(["git", "-C", os.path.join(v, ".context/mupdf"), "describe", "--tags", "--always"], capture_output=True, text=True).stdout.strip() for k, v in builds.items()},
        "elapsed_s": round(time.time() - t_start),
    }
    result = {"meta": meta, "summary": summary, "pixels": pixels, "raw": raw}
    if a.json:
        os.makedirs(os.path.dirname(os.path.abspath(a.json)), exist_ok=True)
        with open(a.json, "w") as f:
            json.dump(result, f, indent=1)

    def fmt(s):
        if s is None:
            return "error"
        if s.get("unsupported"):
            return "n/a"
        return f"{s['median_ms']:.3f}"
    print(f"{'job':<40} {'before':>10} {'after':>10} {'pymupdf':>10}")
    for key in summary:
        print(f"{key:<40} " + " ".join(f"{fmt(summary[key][i]):>10}" for i in impls))
    print(json.dumps(pixels, indent=1))


if __name__ == "__main__":
    main()
