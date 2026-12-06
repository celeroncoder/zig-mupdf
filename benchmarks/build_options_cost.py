#!/usr/bin/env python3
"""Measure what the build options -Dcjk-fonts and -Dhtml cost.

Builds zig-mupdf four times (both options off, each one on, both on) in
ReleaseFast and reports, per build:

  * size of libmupdf.a and of the server binary (as built, and stripped);
  * the server's resident memory when idle, and its high-water mark after it
    has served the text of every page of each test document;
  * in-process numbers from mupdf-build-options-bench for each test document:
    resident memory before the document is opened, after extracting the text
    of every page, after rendering, the process peak, and the median time of
    the text and render loops.

The builds are run alternately for several rounds and the median of the
rounds is reported, so that drift of the machine does not look like a cost.

    python3 benchmarks/build_options_cost.py [--rounds 5] [--out results.json]
                                             [--prefix-root DIR] [--skip-build]
                                             [document ...]

Default documents: examples/example.pdf (an ordinary PDF),
tests/fixtures/pymupdf_text/cjk_not_embedded.pdf (uses the CJK fallback font)
and tests/fixtures/pymupdf_text/rich_text_no_appearance.pdf (uses rich text
layout). Linux only (reads /proc).
"""
import argparse
import http.client
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIGS = {
    "off": ["-Dcjk-fonts=false", "-Dhtml=false"],
    "cjk-fonts": ["-Dcjk-fonts=true", "-Dhtml=false"],
    "html": ["-Dcjk-fonts=false", "-Dhtml=true"],
    "both": ["-Dcjk-fonts=true", "-Dhtml=true"],
}
DEFAULT_DOCS = [
    "examples/example.pdf",
    "tests/fixtures/pymupdf_text/cjk_not_embedded.pdf",
    "tests/fixtures/pymupdf_text/rich_text_no_appearance.pdf",
]
PORT = 18473


def build(prefix_root):
    for name, flags in CONFIGS.items():
        start = time.time()
        subprocess.run(["zig", "build", "-Doptimize=ReleaseFast", *flags, "--prefix", os.path.join(prefix_root, name)], cwd=ROOT, check=True)
        print(f"built {name} in {time.time() - start:.0f} s", file=sys.stderr)


def stripped_size(path):
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "stripped")
        shutil.copy(path, out)
        subprocess.run(["strip", out], check=True)
        return os.path.getsize(out)


def sizes(prefix):
    server = os.path.join(prefix, "bin", "mupdf-server")
    return {
        "lib_bytes": os.path.getsize(os.path.join(prefix, "lib", "libmupdf.a")),
        "server_bytes": os.path.getsize(server),
        "server_stripped_bytes": stripped_size(server),
    }


def status_kb(pid, key):
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith(key):
                return int(line.split()[1])
    return 0


def multipart(data):
    boundary = uuid.uuid4().hex
    body = (
        f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="doc.pdf"\r\n'
        f"Content-Type: application/pdf\r\n\r\n"
    ).encode() + data + f"\r\n--{boundary}--\r\n".encode()
    return body, f"multipart/form-data; boundary={boundary}"


def server_memory(prefix, docs):
    """Idle RSS of the server, then RSS and high-water mark after each
    document has been sent to /text-all three times."""
    proc = subprocess.Popen([os.path.join(prefix, "bin", "mupdf-server"), str(PORT), "--workers", "2"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            try:
                conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=2)
                conn.request("GET", "/health")
                conn.getresponse().read()
                conn.close()
                break
            except OSError:
                time.sleep(0.05)
        time.sleep(0.3)
        result = {"idle_rss_kb": status_kb(proc.pid, "VmRSS:")}
        for doc in docs:
            with open(doc, "rb") as f:
                body, content_type = multipart(f.read())
            for _ in range(3):
                conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=60)
                conn.request("POST", "/text-all", body=body, headers={"Content-Type": content_type})
                response = conn.getresponse()
                response.read()
                conn.close()
                if response.status != 200:
                    raise RuntimeError(f"/text-all {doc}: HTTP {response.status}")
            result[os.path.basename(doc)] = {"rss_kb": status_kb(proc.pid, "VmRSS:"), "hwm_kb": status_kb(proc.pid, "VmHWM:")}
        return result
    finally:
        proc.terminate()
        proc.wait()


def probe(prefix, doc, iters):
    out = subprocess.run([os.path.join(prefix, "bin", "mupdf-build-options-bench"), doc, "--iters", str(iters)], capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def median_dict(samples):
    """Median of every numeric leaf over a list of equally shaped dicts."""
    first = samples[0]
    if isinstance(first, dict):
        return {key: median_dict([s[key] for s in samples]) for key in first}
    return statistics.median(samples)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("docs", nargs="*")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--iters", type=int, default=15, help="iterations of the text and render loops per run")
    parser.add_argument("--prefix-root", default=os.path.join(ROOT, "zig-out", "build-options"))
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--out")
    args = parser.parse_args()
    docs = [os.path.join(ROOT, d) for d in (args.docs or DEFAULT_DOCS)]

    if not args.skip_build:
        build(args.prefix_root)
    prefixes = {name: os.path.join(args.prefix_root, name) for name in CONFIGS}

    rounds = {name: [] for name in CONFIGS}
    for n in range(args.rounds):
        for name, prefix in prefixes.items():
            rounds[name].append({
                "server": server_memory(prefix, docs),
                "library": {os.path.basename(d): probe(prefix, d, args.iters) for d in docs},
            })
        print(f"round {n + 1}/{args.rounds} done", file=sys.stderr)

    results = {name: {"size": sizes(prefixes[name]), **median_dict(rounds[name])} for name in CONFIGS}
    if args.out:
        with open(args.out, "w") as f:
            json.dump({"rounds": args.rounds, "iters": args.iters, "results": results}, f, indent=1)
            f.write("\n")

    mb = lambda b: f"{b / 1e6:.2f}"
    kb = lambda k: f"{k / 1024:.1f}"
    base = results["off"]
    print("\nBinary size, MB (difference from off)")
    print(f"{'build':<10} {'libmupdf.a':>18} {'server':>18} {'server, stripped':>18}")
    for name, r in results.items():
        cells = [f"{mb(r['size'][k])} ({(r['size'][k] - base['size'][k]) / 1e6:+.2f})" for k in ("lib_bytes", "server_bytes", "server_stripped_bytes")]
        print(f"{name:<10} " + " ".join(f"{c:>18}" for c in cells))

    print("\nServer (2 workers) resident memory, MB")
    names = [os.path.basename(d) for d in docs]
    print(f"{'build':<10} {'idle':>8} " + " ".join(f"{'peak after ' + n[:22]:>34}" for n in names))
    for name, r in results.items():
        print(f"{name:<10} {kb(r['server']['idle_rss_kb']):>8} " + " ".join(f"{kb(r['server'][n]['hwm_kb']):>34}" for n in names))

    for n in names:
        print(f"\nIn-process, {n}: resident memory in MB, median time in ms")
        print(f"{'build':<10} {'idle':>7} {'after text':>11} {'after render':>13} {'peak':>7} {'text ms':>9} {'render ms':>10} {'text bytes':>11}")
        for name, r in results.items():
            p = r["library"][n]
            print(f"{name:<10} {kb(p['idle_rss_kb']):>7} {kb(p['rss_after_text_kb']):>11} {kb(p['rss_after_render_kb']):>13} {kb(p['peak_rss_kb']):>7} {p['text_ms']:>9.2f} {p['render_ms']:>10.2f} {int(p['text_bytes']):>11}")


if __name__ == "__main__":
    main()
