#!/usr/bin/env python3
"""Before/after server benchmark: two zig-mupdf server builds plus PyMuPDF.

Each round starts every server fresh (order rotates per round), then runs a
closed-loop load (same method as benchmarks/loadgen.py) per scenario and
records latency, throughput, server CPU per request (utime + stime of the
server's whole process tree, from /proc) and the server's peak RSS (sum of
VmRSS over the process tree, sampled every 20 ms, plus VmHWM at the end).

Scenarios use examples/example.pdf (1.3 MB, 72 pages):
  repeat  every request uploads the same bytes (a server-side cache can help)
  unique  every request uploads different bytes (a comment appended after
          %%EOF), so no cache can help: "one-off" documents

    python3 benchmarks/before_after_server.py --before ../before --after . \
        --python /tmp/venv/bin/python --rounds 3 --json benchmarks/results/before_after_server.json

Both zig servers run with --workers 2; uvicorn runs python_server.py with
--workers 2. By default the servers and this load generator are all pinned to
CPUs 0,1 (2 vCPUs), so the setup stays the same when the VM's CPU count changes;
pass --client-cpus 2,3 on a 4-vCPU machine to give the client its own cores.
"""
import argparse
import json
import os
import statistics
import subprocess
import sys
import threading
import time
import uuid

import httpx

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
TICK_MS = 1000.0 / os.sysconf("SC_CLK_TCK")
PIN = []

# (key, endpoint, fields, docs, concurrency, requests, keepalive)
SCENARIOS = [
    ("text p0 repeat c=1", "/text", {"page": "0"}, "repeat", 1, 60, False),
    ("text p0 repeat c=8", "/text", {"page": "0"}, "repeat", 8, 240, False),
    ("text p0 repeat c=8 keep-alive", "/text", {"page": "0"}, "repeat", 8, 240, True),
    ("text p0 unique c=1", "/text", {"page": "0"}, "unique", 1, 60, False),
    ("text p0 unique c=8", "/text", {"page": "0"}, "unique", 8, 160, False),
    ("text all pages via 72x /text c=1", "/text", "pages", "repeat", 1, 72, False),
    ("render 2x p0 repeat c=1", "/render", {"page": "0", "scale": "2"}, "repeat", 1, 24, False),
    ("render 2x p0 repeat c=8", "/render", {"page": "0", "scale": "2"}, "repeat", 8, 64, False),
    ("render 2x p0 unique c=1", "/render", {"page": "0", "scale": "2"}, "unique", 1, 24, False),
    ("render 2x p0 unique c=8", "/render", {"page": "0", "scale": "2"}, "unique", 8, 64, False),
    ("text-all repeat c=1", "/text-all", {}, "repeat", 1, 8, False),
    ("text-all repeat c=8", "/text-all", {}, "repeat", 8, 24, False),
    ("text-all unique c=1", "/text-all", {}, "unique", 1, 6, False),
    ("text-all unique c=8", "/text-all", {}, "unique", 8, 16, False),
]


def encode_multipart(pdf_bytes, fields):
    boundary = uuid.uuid4().hex
    parts = [f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode() for k, v in fields.items()]
    parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="doc.pdf"\r\n'
                 f"Content-Type: application/pdf\r\n\r\n".encode() + pdf_bytes + b"\r\n")
    parts.append(f"--{boundary}--\r\n".encode())
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def pct(v, p):
    if not v:
        return None
    k = (len(v) - 1) * p / 100.0
    lo, hi = int(k), min(int(k) + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def tree(pid):
    pids, stack = [], [pid]
    while stack:
        p = stack.pop()
        pids.append(p)
        try:
            for t in os.listdir(f"/proc/{p}/task"):
                with open(f"/proc/{p}/task/{t}/children") as f:
                    stack += [int(x) for x in f.read().split()]
        except OSError:
            pass
    return pids


def tree_cpu_ms(pid):
    total = 0.0
    for p in tree(pid):
        try:
            with open(f"/proc/{p}/stat") as f:
                fields = f.read().rsplit(")", 1)[1].split()
            total += (int(fields[11]) + int(fields[12])) * TICK_MS
        except OSError:
            pass
    return total


def tree_status_kb(pid, key):
    total = 0
    for p in tree(pid):
        try:
            with open(f"/proc/{p}/status") as f:
                for line in f:
                    if line.startswith(key):
                        total += int(line.split()[1])
        except OSError:
            pass
    return total


class RssSampler(threading.Thread):
    def __init__(self, pid):
        super().__init__(daemon=True)
        self.pid, self.peak, self.stop = pid, 0, threading.Event()

    def run(self):
        while not self.stop.is_set():
            self.peak = max(self.peak, tree_status_kb(self.pid, "VmRSS:"))
            time.sleep(0.02)


def run_load(url, endpoint, bodies, concurrency, keepalive, timeout=300.0):
    lock = threading.Lock()
    nxt = [0]
    lat, errors = [], []

    def worker():
        headers = {} if keepalive else {"Connection": "close"}
        with httpx.Client(timeout=timeout, headers=headers) as client:
            while True:
                with lock:
                    i = nxt[0]
                    if i >= len(bodies):
                        return
                    nxt[0] += 1
                content, ctype = bodies[i]
                t0 = time.perf_counter()
                try:
                    r = client.post(url + endpoint, content=content, headers={"Content-Type": ctype})
                    _ = r.content
                    ok, code = r.status_code == 200, r.status_code
                except Exception as e:  # noqa: BLE001
                    ok, code = False, type(e).__name__
                dt = (time.perf_counter() - t0) * 1000
                with lock:
                    (lat.append(dt) if ok else errors.append(code))

    threads = [threading.Thread(target=worker) for _ in range(concurrency)]
    t0 = time.perf_counter()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    wall = time.perf_counter() - t0
    lat.sort()
    return {"ok": len(lat), "errors": len(errors), "error_codes": sorted(set(map(str, errors)))[:3],
            "wall_s": wall, "rps": len(lat) / wall if wall else 0,
            "p50_ms": pct(lat, 50), "p95_ms": pct(lat, 95), "p99_ms": pct(lat, 99)}


def make_bodies(pdf, fields, docs, n):
    if fields == "pages":
        return [encode_multipart(pdf, {"page": str(i)}) for i in range(n)]
    if docs == "repeat":
        one = encode_multipart(pdf, fields)
        return [one] * n
    return [encode_multipart(pdf + f"\n%nonce {uuid.uuid4().hex}\n".encode(), fields) for _ in range(n)]


def wait_ready(url, proc, timeout=60):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if proc.poll() is not None:
            raise RuntimeError(f"server exited early ({proc.returncode})")
        try:
            if httpx.get(url + "/health", timeout=1).status_code == 200:
                return
        except Exception:  # noqa: BLE001
            time.sleep(0.2)
    raise RuntimeError("server did not become ready")


def start(impl, builds, python, port):
    if impl == "pymupdf":
        cmd = [python, "-m", "uvicorn", "python_server:app", "--host", "127.0.0.1", "--port", str(port),
               "--workers", "2", "--log-level", "warning"]
        return subprocess.Popen(PIN + cmd, cwd=HERE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    exe = os.path.join(builds[impl], "zig-out", "bin", "mupdf-server")
    return subprocess.Popen(PIN + [exe, str(port), "--workers", "2"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--before", required=True)
    ap.add_argument("--after", required=True)
    ap.add_argument("--python", default=sys.executable)
    ap.add_argument("--pdf", default=os.path.join(ROOT, "examples", "example.pdf"))
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--only", default="", help="substring filter on scenario keys")
    ap.add_argument("--json", default="")
    ap.add_argument("--server-cpus", default="0,1", help="taskset for the servers ('' = no pinning)")
    ap.add_argument("--client-cpus", default="0,1", help="CPUs for this load generator ('' = no pinning)")
    a = ap.parse_args()
    global SCENARIOS
    SCENARIOS = [x for x in SCENARIOS if a.only in x[0]]
    if a.client_cpus:
        os.sched_setaffinity(0, {int(c) for c in a.client_cpus.split(",")})
    global PIN
    PIN = ["taskset", "-c", a.server_cpus] if a.server_cpus else []
    builds = {"before": os.path.abspath(a.before), "after": os.path.abspath(a.after)}
    impls = ["before", "after", "pymupdf"]
    pdf = open(a.pdf, "rb").read()
    raw = {s[0]: {i: [] for i in impls} for s in SCENARIOS}
    peak = {i: [] for i in impls}
    t_start = time.time()

    for r in range(a.rounds):
        order = impls[r % 3:] + impls[:r % 3]
        for impl in order:
            port = a.port + impls.index(impl)
            url = f"http://127.0.0.1:{port}"
            proc = start(impl, builds, a.python, port)
            try:
                wait_ready(url, proc)
                time.sleep(1.0)
                idle_rss = tree_status_kb(proc.pid, "VmRSS:")
                sampler = RssSampler(proc.pid)
                sampler.start()
                for key, endpoint, fields, docs, c, n, ka in SCENARIOS:
                    # "repeat" measures steady state: warm with the same bytes (a cache
                    # admits a document on its second sighting). "unique" warms with
                    # another document, so nothing it sends is ever cached.
                    wfields = fields if fields != "pages" else {"page": "0"}
                    wpdf = pdf if docs == "repeat" else pdf + b"\n%warm\n"
                    run_load(url, endpoint, make_bodies(wpdf, wfields, "repeat", 3), 1, ka)
                    bodies = make_bodies(pdf, fields, docs, n)
                    s0 = RssSampler(proc.pid)
                    s0.start()
                    cpu0 = tree_cpu_ms(proc.pid)
                    res = run_load(url, endpoint, bodies, c, ka)
                    cpu1 = tree_cpu_ms(proc.pid)
                    s0.stop.set()
                    s0.join()
                    del bodies
                    res["cpu_ms_per_req"] = (cpu1 - cpu0) / res["ok"] if res["ok"] else None
                    res["peak_rss_kb"] = s0.peak
                    res["unsupported"] = res["ok"] == 0 and res["error_codes"] == ["404"]
                    raw[key][impl].append(res)
                sampler.stop.set()
                sampler.join()
                peak[impl].append({"idle_rss_kb": idle_rss, "peak_rss_kb": sampler.peak,
                                   "hwm_kb": tree_status_kb(proc.pid, "VmHWM:")})
            finally:
                proc.terminate()
                proc.wait(timeout=20)
            time.sleep(1.0)
        print(f"round {r + 1}/{a.rounds} done ({time.time() - t_start:.0f} s)", file=sys.stderr, flush=True)

    summary = {}
    for key, *_ in SCENARIOS:
        summary[key] = {}
        for impl in impls:
            rs = raw[key][impl]
            if all(x["unsupported"] for x in rs):
                summary[key][impl] = {"unsupported": True}
                continue
            rs = [x for x in rs if x["ok"]]
            med = lambda f: statistics.median(x[f] for x in rs if x[f] is not None)  # noqa: E731
            summary[key][impl] = {f: med(f) for f in ("rps", "p50_ms", "p95_ms", "p99_ms", "cpu_ms_per_req", "peak_rss_kb", "wall_s")}
            summary[key][impl]["errors"] = sum(x["errors"] for x in raw[key][impl])
    mem = {i: {f: statistics.median(x[f] for x in peak[i]) for f in ("idle_rss_kb", "peak_rss_kb", "hwm_kb")} for i in impls}
    meta = {"date": time.strftime("%Y-%m-%d %H:%M"), "nproc": os.cpu_count(),
            "server_cpus": a.server_cpus, "client_cpus": a.client_cpus,
            "cpu": next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?"), "rounds": a.rounds,
            "workers": 2, "pdf_bytes": len(pdf), "elapsed_s": round(time.time() - t_start)}
    if a.json:
        os.makedirs(os.path.dirname(os.path.abspath(a.json)), exist_ok=True)
        with open(a.json, "w") as f:
            json.dump({"meta": meta, "summary": summary, "memory": mem, "raw": raw, "raw_memory": peak}, f, indent=1)

    print(f"{'scenario':<36} " + " ".join(f"{i:>24}" for i in impls))
    for key in summary:
        cells = []
        for i in impls:
            s = summary[key][i]
            cells.append("n/a" if s.get("unsupported") else f"{s['p50_ms']:.1f}ms {s['rps']:.1f}/s {s['cpu_ms_per_req']:.1f}cpu")
        print(f"{key:<36} " + " ".join(f"{c:>24}" for c in cells))
    print(json.dumps(mem, indent=1))


if __name__ == "__main__":
    main()
