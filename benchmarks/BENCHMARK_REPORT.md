# zig-mupdf vs PyMuPDF Benchmark Report

**Date:** 2026-10-17
**PDF:** `examples/example.pdf` (1,338 KB, 72 pages). The file has an HTML page appended after `%%EOF`, so **both** engines run MuPDF's xref repair on every open.

## Machine

| | |
|---|---|
| CPU | Intel Xeon @ 2.60 GHz, **2 vCPUs** (`Thread(s) per core: 2`, so most likely one physical core with SMT) |
| RAM | 7.8 GiB |
| OS | Linux 6.1 (cloud VM) |
| Zig | 0.15.2, `-Doptimize=ReleaseFast`, MuPDF 1.28.0 vendored |
| Python | 3.12.3, PyMuPDF 1.28.2 (MuPDF 1.28.2), FastAPI 0.143.3, uvicorn 0.54.0 |

The load generator (Python) runs on the same 2 vCPUs as the servers and competes with them for CPU. Absolute numbers are about 2× slower than the March report, which was run on a different (faster, unspecified) machine. Compare the columns within this report, not with the old one.

## 1. Sequential HTTP latency (original methodology)

`python3 benchmarks/benchmark.py`: 20 iterations + 3 warm-up, one request at a time. Zig server with its defaults (2 workers); uvicorn with 1 worker, as in the original report.

| Endpoint | zig-mupdf (ms) | PyMuPDF (ms) | Speedup | March report (zig / py) |
|---|---:|---:|---:|---:|
| GET /health | 0.70 | 0.89 | 1.3× | 0.55 / 0.41 |
| POST /info | **5.17** | 9.73 | 1.9× | 2.62 / 4.72 |
| POST /text (page 0) | **18.34** | 23.75 | 1.3× | 9.80 / 13.51 |
| POST /text (page 35) | **18.36** | 23.61 | 1.3× | 9.98 / 12.75 |
| POST /search (common) | **19.06** | 28.69 | 1.5× | 9.91 / 14.70 |
| POST /search (rare) | **19.82** | 25.22 | 1.3× | 9.85 / 12.88 |
| POST /render 1× | **45.79** | 48.17 | 1.1× | 23.12 / 25.27 |
| POST /render 2× | **89.24** | 93.93 | 1.1× | 44.00 / 49.47 |

Geometric mean: zig-mupdf is **1.3×** faster (March: 1.2×). The relative picture is unchanged.

## 2. Concurrency: throughput and latency

`python3 benchmarks/concurrency_benchmark.py -n 48`. Both servers run **N = 2 workers (= CPU count)**: `mupdf-server --workers 2` versus `uvicorn python_server:app --workers 2`. A closed-loop load keeps *c* requests in flight (`benchmarks/loadgen.py`, multipart body pre-encoded). There are 192 requests per level for `/text` (page 0) and 48 for `/render` (page 0, scale 2).

| Endpoint | c | zig req/s | py req/s | zig p50 / p95 / p99 ms | py p50 / p95 / p99 ms |
|---|---:|---:|---:|---:|---:|
| /text | 1 | **54.3** | 40.1 | 18.0 / 20.6 / 22.9 | 24.4 / 27.8 / 30.9 |
| /text | 2 | **100.6** | 64.3 | 18.3 / 23.1 / 42.0 | 25.9 / 47.8 / 61.3 |
| /text | 4 | **95.2** | 72.7 | 37.2 / 59.4 / 72.1 | 50.8 / 91.4 / 99.1 |
| /text | 8 | **89.4** | 72.0 | 75.0 / 121.5 / 131.4 | 100.2 / 159.6 / 170.7 |
| /render 2× | 1 | **11.5** | 10.5 | 85.5 / 94.1 / 102.7 | 94.6 / 100.5 / 111.7 |
| /render 2× | 2 | **20.5** | 16.8 | 85.8 / 134.7 / 147.4 | 97.4 / 185.6 / 187.5 |
| /render 2× | 4 | **20.2** | 18.5 | 171.5 / 248.5 / 255.7 | 187.6 / 369.6 / 397.1 |
| /render 2× | 8 | **19.9** | 17.9 | 348.6 / 488.0 / 499.6 | 386.5 / 599.3 / 721.8 |

* Both servers scale from c=1 to c=2 and then plateau, since 2 vCPUs are saturated. Zig gets 1.85× on `/text` and 1.78× on `/render`; PyMuPDF gets 1.60× on both.
* Zig's throughput edge is **1.24–1.56× on /text** and **1.09–1.22× on /render**. The gap is per-request overhead (Python HTTP, multipart parsing, ASGI); rendering is engine-bound on both sides.
* The tail latency gap is larger than the median gap: at c=8 on `/render`, p99 is 500 vs 722 ms.
* **Where Zig doesn't win:** in a short exploratory run (`-n 16`), PyMuPDF had the *lower* `/render` p50 at c=8 (271 vs 329 ms), though with a much worse p95/p99. The Zig server queues requests strictly FIFO across 2 workers, which evens out latency rather than minimizing the median. In the full run above, Zig won p50 as well, but the medians are within ~10%.

Before this PR, the Zig server was single-threaded: `/render` was flat at ~11.5 req/s for every c, and `/text` at ~52 req/s (see VERIFICATION.md, Issue 2). Against `uvicorn --workers 2`, it would have **lost** on throughput at c ≥ 2.

## 3. In-process engine comparison (no HTTP)

`python3 benchmarks/engine_benchmark.py -n 50`. It runs `zig-out/bin/mupdf-engine-bench` (`benchmarks/engine_bench.zig`) and the same operations through PyMuPDF in-process. Every operation starts from the in-memory PDF bytes.

| Operation | zig median | PyMuPDF median | zig p95 | PyMuPDF p95 | PyMuPDF / zig |
|---|---:|---:|---:|---:|---:|
| open + page count | 2.45 ms | **2.37 ms** | 3.10 | 2.71 | 0.97× |
| open + load + text | **16.12 ms** | 18.34 ms | 17.85 | 19.23 | 1.14× |
| open + load + render 1× + PNG | 40.01 ms | 40.08 ms | 46.12 | 51.30 | 1.00× |
| open + load + render 2× + PNG | **81.56 ms** | 85.15 ms | 88.33 | 93.37 | 1.04× |

**The engines are effectively equal**, since both are MuPDF 1.28. PyMuPDF is slightly faster at open (at the time `Document.openFromMemory` copied its input; it is zero-copy now, see the per-phase section below). Zig is 14% faster at text, which includes PyMuPDF's conversion to a Python `str`. Render and PNG encoding are identical within noise. So the HTTP-level speedups above come from the server and framework layer, not from the PDF engine.

Earlier review figures for comparison (different methodology: Zig over HTTP vs PyMuPDF in-process): Zig over HTTP 26 ms text / 106 ms render 2×, PyMuPDF in-process 20 / 96 ms. Here, Zig over HTTP at c=1 is 18.0 ms text / 85.5 ms render 2×, and PyMuPDF in-process is 18.3 / 85.2 ms. HTTP overhead in the Zig server is now ~2 ms for text and ~4 ms for render (upload + response).

## Open and image-heavy render, per phase (2026-12-06)

The table above predates two changes: `Document.openFromMemory` is now zero-copy, and the vendored MuPDF moved from a pre-release 1.28 snapshot (2026-03-26) to the 1.28.6 tag. This section measures both, phase by phase, with no PNG encode.

Machine: Intel Xeon 6975P-C, 2 vCPUs, Zig 0.15.2 `-Doptimize=ReleaseFast`, PyMuPDF 1.28.2 (MuPDF 1.28.2). Each cell is the median of per-process medians (fresh process, 3 warm-ups, 20 iterations; 9 processes for the image-heavy file, 5 for the others), min..max in brackets. Corpus: `benchmarks/gen_image_corpus.py` (6 pages, one 1600x1200 and one 1200x900 progressive JPEG per page, 6.9 MB), rendered at 2x to a raw RGB pixmap.

| phase (ms) | zig before | zig after | PyMuPDF |
|---|---:|---:|---:|
| open, 6.9 MB | 1.117 (0.842..1.204) | **0.040** (0.032..0.044) | 0.272 (0.244..0.284) |
| open, 50 MB (padded) | 22.33 (21.89..23.73) | **0.041** (0.034..0.043) | 0.234 (0.194..0.303) |
| render image-heavy page 0 | 87.51 (86.64..99.13) | 80.76 (79.72..86.04) | **77.15** (76.18..78.23) |
| render example.pdf page 0 | **19.54** (19.43..19.93) | 19.98 (19.75..20.28) | 20.50 (20.39..20.80) |
| render example.pdf page 10 | **18.47** (18.30..18.56) | 18.87 (18.81..19.08) | 19.41 (19.35..19.46) |

- **Open** was a full copy of the input (about 0.15 ms per MB here, 0.45 ms per MB on the 50 MB file once it falls out of cache). Zero-copy open is flat at 0.04 ms regardless of size, and faster than PyMuPDF, which also wraps the caller's bytes without copying (`fz_open_memory`) but pays Python binding overhead. `openFromMemoryCopy` keeps the old cost for callers who need it.
- **Image-heavy render** was 13.4% slower than PyMuPDF and is now 4.7% slower. A profile put 8.6% of render time in a byte-at-a-time copy loop in MuPDF's DCT filter (`next_dctd`), hit whenever a JPEG scanline is wider than the filter's 4096-byte buffer. Upstream replaced the loop with `memcpy` before the 1.28.0 release; the vendored snapshot predated that. The remaining gap is compiler code generation (Zig's clang vs the wheel's GCC) in libjpeg's progressive Huffman decoder and MuPDF's image scaler: same source, same pixels. Adding `-O3` for the C code moved it by under 1% and was not kept.
- **Other pages** render about 2% slower on 1.28.6 than on the old snapshot, still ahead of PyMuPDF.
- **Pixels are unchanged**: all 72 pages of `examples/example.pdf` and the four renderable test fixtures hash identically (SHA-256 of the 2x pixmap) before and after, and match PyMuPDF on every page compared.

Reproduce:

```bash
zig build -Doptimize=ReleaseFast
python3 benchmarks/gen_image_corpus.py                        # benchmarks/results/image_heavy.pdf
python3 benchmarks/gen_image_corpus.py big50.pdf --pad-mb 50  # optional large file
python3 benchmarks/open_render_benchmark.py --rounds 9
python3 benchmarks/open_render_benchmark.py --pdf examples/example.pdf --page 10
```

## 4. PNG encoding (KHU-8)

**Date:** 2026-12-06, on an Intel Xeon 6975P-C, 2 vCPUs (a different VM from Sections 1–3, so compare within this table only). Zig 0.15.2 `ReleaseFast`, MuPDF 1.28.6 vendored, PyMuPDF 1.28.6 (MuPDF 1.28.6). Re-measured after the 1.28.6 bump; the only material change from the pre-release snapshot is the photo page's fast pipeline (89.1 → 81.6 ms), from the DCT filter fix described in the per-phase section above.

MuPDF's PNG writer always uses row filter "none" and zlib level 6. On a 2× text page that is ~35 ms of a ~37 ms render. `Pixmap.toPngWith(alloc, .{ .compression = .fast })` (and the server's `/render`) uses an encoder in `src/mupdf_shim.c` that writes the same PNG chunks (IHDR, pHYs, IDAT, IEND) and the same unpremultiplied pixels, and chooses the deflate setup from the pixels:

* **Flat / vector content** (≥60% of bytes unchanged from the row above, sampled every 8th row): filter none + zlib level 1. Repeated glyphs are still matched.
* **Photographic content**: filter "up" + `Z_RLE`. Filtered photos only have short-distance redundancy, so RLE is both faster and smaller than MuPDF's unfiltered level 6.

Unsupported pixmaps (spot colours, non-device ICC colourspaces that MuPDF embeds as iCCP, CMYK) fall back to MuPDF's encoder. The tests decode both encoders' output and require identical pixels on gray/RGB, with/without alpha, flat/noisy and odd sizes. Pillow decodes the server output to the same pixels too.

Corpus: `examples/example.pdf` page 0, plus `benchmarks/make_corpus.py` (deterministic): `text.pdf` (dense Helvetica text) and `images.pdf` (two photo-like JPEGs per page). `python3 benchmarks/png_benchmark.py -n 30`, page 0, medians:

| PDF | render 2× + PNG (MuPDF) | render 2× + PNG (fast) | speedup | render 1× + PNG (MuPDF) | render 1× + PNG (fast) | speedup | render 2× + JPEG q85 | PyMuPDF render 2× + PNG |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| example.pdf | 65.7 ms | **36.7 ms** | 1.79× | 32.3 ms | **23.6 ms** | 1.37× | 102.4 ms | 65.9 ms |
| text.pdf | 37.4 ms | **13.0 ms** | 2.88× | 11.4 ms | **4.7 ms** | 2.45× | 74.9 ms | 40.4 ms |
| images.pdf | 166.2 ms | **81.6 ms** | 2.04× | 50.2 ms | **29.7 ms** | 1.69× | 139.5 ms | 164.9 ms |

Encoder alone on the 2× pixmap:

| PDF | PNG (MuPDF) | PNG (fast) | JPEG q85 | PNG (MuPDF) size | PNG (fast) size | JPEG q85 size |
|---|---:|---:|---:|---:|---:|---:|
| example.pdf | 41.7 ms | **11.4 ms** | 75.7 ms | 380 KB | 409 KB (+8%) | 419 KB |
| text.pdf | 35.2 ms | **8.6 ms** | 73.0 ms | 227 KB | 267 KB (+18%) | 339 KB |
| images.pdf | 101.7 ms | **29.3 ms** | 84.2 ms | 3869 KB | 2729 KB (−29%) | 410 KB |

**What didn't win:**

* **JPEG** (`Pixmap.toJpeg`, `/render format=jpeg`): MuPDF's bundled libjpeg has no SIMD, so q85 costs 73–84 ms per 2× page, which is *slower* than MuPDF's PNG. On text it is also larger (339 vs 227 KB) and lossy. It only wins on bytes for photo pages (410 KB vs 3.9 MB). It stays available as an opt-in for bandwidth-bound photo/scan rendering, not as a speed fix.
* **libdeflate** (measured in a standalone harness on the same raw 2× pixmaps): level 1 is ~6.3 ms vs zlib level 1's ~8.7 ms on the text page, and about the same as `Z_RLE` on photos (~34 vs ~29 ms). That saves ~2 ms per text page, which doesn't justify vendoring and maintaining a second deflate library. zlib-ng/fpng were not tried for the same reason; zlib level 1 already takes most of the gain.
* **Plain level knob** (filter none, zlib 1, no content check): same as `.fast` on text, but only ~1.15× on photo pages (83 vs 95 ms, measured on the pre-1.28.6 snapshot) and no size win. The "up" + RLE path is what makes photo-page encoding 3.5× faster and 29% smaller.

`toPng` and `savePng` keep MuPDF's encoder, so library output bytes are unchanged unless the caller asks for `.fast`. The server's `format=png-small` keeps the old behaviour.

## 5. Whole-document batch: sequential vs parallel

`python3 benchmarks/batch_benchmark.py -n 15` (2026-12-06, re-measured on MuPDF 1.28.6 with zero-copy `openFromMemory`). Sections 1–4 time one page per call; this one times **all 72 pages** of `examples/example.pdf` per call, starting from the PDF bytes (open included). Each configuration runs in a fresh process: 3 warm-ups, then the median of 15.

Machine for this section only: Intel Xeon 6975P-C, **2 vCPUs**, Zig 0.15.2 `ReleaseFast`, PyMuPDF 2.2 (MuPDF 1.28.6). It is a different, faster VM than the one used for sections 1–3, so compare within this table only.

* **zig sequential** is the code path that existed before `mupdf.batch`: one context, one document, a `loadPage` + `getText` / `toPixmap` loop.
* **zig batch, T threads** is `mupdf.batch.textAll` / `renderAll` with `max_threads = T`.
* **PyMuPDF multiprocessing** is PyMuPDF's documented way around the GIL: N processes, each opens the file and takes every Nth page, and the text is pickled back to the parent. "New pool" creates the process pool inside the timed call; "warm pool" reuses one that already exists.

| All 72 pages | median | min – max | vs zig sequential |
|---|---:|---:|---:|
| **Text** | | | |
| zig sequential (before) | 692.5 ms | 672.0 – 735.3 | 1.00× |
| zig batch, 1 thread | 680.3 ms | 674.5 – 704.5 | 1.02× |
| **zig batch, 2 threads** | **363.7 ms** | 355.9 – 409.0 | **1.90×** |
| PyMuPDF, in-process loop | 745.4 ms | 728.7 – 764.5 | 0.93× |
| PyMuPDF multiprocessing, 2 procs, new pool | 418.8 ms | 401.8 – 462.3 | 1.65× |
| PyMuPDF multiprocessing, 2 procs, warm pool | 373.9 ms | 366.6 – 413.3 | 1.85× |
| **Render 1×, no PNG encode** | | | |
| zig sequential (before) | 990.5 ms | 978.3 – 1016.8 | 1.00× |
| zig batch, 1 thread | 1004.2 ms | 994.2 – 1080.4 | 0.99× |
| **zig batch, 2 threads** | **571.0 ms** | 551.7 – 808.0 | **1.73×** |
| PyMuPDF, in-process loop | 976.6 ms | 973.3 – 1015.9 | 1.01× |

* **Text is 1.90× faster with 2 threads on 2 cores** (693 → 364 ms). The missing 0.10× is the second open of the document (this file needs xref repair on every open, about 1.8 ms; the bytes themselves are borrowed, not copied), thread start-up, and the serial page-tree and result bookkeeping.
* **Render scales less well, 1.73×.** Each worker has its own context, so each one loads fonts and builds its glyph cache separately, and every page's pixmap is copied into the result (about 100 MB for this document).
* **The batch API costs nothing when it cannot help.** With one thread it is within noise of the plain loop for text and 1.4% slower for render (the pixmap copy).
* **Where Zig does not win by much:** a PyMuPDF process pool that is already running gets within 3% on text (374 vs 364 ms). The GIL stops PyMuPDF from doing this *inside one process*; it does not stop a multi-process design. What the Zig version saves is the pool itself: no worker processes to keep alive, no pickling, an in-memory document works (the pool needs a file path or has to ship the bytes to every process), and a call that has to create its pool takes 419 ms. PyMuPDF multiprocessing render was not measured: returning the pixmaps would add about 100 MB of pickling per run.
* **Not measured: more than 2 cores.** This VM has 2 vCPUs. Workers share no MuPDF state and claim pages from an atomic counter, so there is no lock on the hot path, but the scaling beyond 2 cores is unverified.

**Correctness.** Before timing, the script checks that the batch text is byte-identical to the sequential text with 1, 2, 3 and 8 threads on `example.pdf` (192,788 bytes of output), on four repository fixtures, and on a generated dense 40-page PDF. The unit tests check the same for text and, pixel for pixel, for rendering.

**Server.** `POST /text-all` on the example server (2 workers, 2 batch threads) returns all 72 pages in 373–421 ms over HTTP (10 requests), against 72 separate `/text` requests at about 14 ms each (roughly 1 s, serially). Six concurrent `/text-all` requests share the one spare thread: each response reports `threads` 1 or 2, and all six bodies are identical.

## 6. Server document cache and keep-alive (KHU-9)

The example server keeps recently used documents open per worker (cached the second time the same bytes arrive) and keeps each page's extracted text with its document. `/text-all` on a cached document returns the pages it already holds and runs `mupdf.batch` only over the missing span. A/B against `main` at 1a74e7c (MuPDF 1.28.6, fast PNG, `/text-all`), 2026-12-06.

Machine: Intel Xeon 6975P-C, 4 vCPUs, Zig 0.15.2 `ReleaseFast`. Each server is pinned to 2 CPUs (`taskset -c 0,1`, `--workers 2`, so 2 batch threads), and the load generator to the other 2. Clients send `Connection: close` unless marked keep-alive. Base and branch rounds alternate. Each cell is the median of 3 rounds, over all 72 pages of `examples/example.pdf`.

| Scenario | main | doc cache | |
|---|---:|---:|---:|
| `/text` same PDF + page, c=1 p50 | 13.8 ms | **1.5 ms** | −89% |
| `/text` same PDF + page, c=8 req/s (p95) | 139 (56 ms) | **951** (8 ms) | 6.8× |
| `/text` same PDF, rotating pages, c=8 req/s (p95) | 144 (57 ms) | 329 (41 ms) | 2.3× |
| `/text` unique PDF per request, c=1 p50 / c=8 req/s | 14.0 ms / 131.5 | 14.1 ms / 131.2 | parity |
| `/text` keep-alive client, c=8 req/s | 137 | 1,032 | |
| `/render` 2× PNG, c=1 p50 | 35.7 ms | 28.6 ms | −20% |
| `/render` 2× PNG, c=8 req/s (p95) | 51.4 (142 ms) | 64.0 (116 ms) | 1.25× |
| `/render` 2× JPEG q85, c=1 p50 | 101.1 ms | 91.7 ms | −9% |
| `/text-all` same PDF, c=1 p50 | 374 ms | **2.1 ms** | |
| `/text-all` same PDF, c=4 req/s | 2.7 | 342 | |
| `/text-all` unique PDF per request, c=1 p50 / c=4 req/s | 375 ms / 2.7 | 369 ms / 2.7 | parity |

* **Repeat documents** skip the open (about 2.5 ms of xref repair for this file) and keep their fonts and images in the store, which is where the `/render` gain comes from. Repeat pages also skip text extraction.
* **`/text-all` on a repeat document** is served from the page-text cache: from the third request on, no page is extracted again and no batch thread is used (`threads` is 0 in the response). The first request is a plain batch. The second admits the document and fills the text cache. A document that `/text` already cached runs the batch only over the pages still missing.
* **Unique uploads cost only the hash** (XxHash3, about 20 µs for 1.3 MB): they are never copied or cached, so first-touch `/text` and `/text-all` match `main`. The per-round spread of unique `/text-all` at c=4 (p50 1.13–1.35 s on both builds) comes from the two requests competing for the one spare batch thread.
* **Keep-alive** helps only clients that reuse connections. `main` closes after every response, so its keep-alive row equals its close row.
* **What the cache cannot help:** traffic where every upload is new. Gains on repeat documents depend on the same bytes reaching the same worker again. With N workers, a document is cached separately on each one.

**Correctness and memory.**
* **Request mixups:** 48 one-page PDFs with unique tokens, 40 requests each (1,920 in total), shuffled at c=8 over keep-alive and close connections. Each request goes to `/text`, `/search`, `/text-all` or `/render`, and `/render` PNGs are compared with an uncached render of the same token. 0 mismatches.
* **Differential check:** all 13 `tests/fixtures/*.pdf` plus 30 byte-mutated copies of `multipage.pdf`, each sent 3× through `/info`, `/text` (pages 0 and 1), `/search`, `/render` (`png`, `jpeg`, `png-small`) and `/text-all` (all pages, `1..3`, from page 9). That is 1,290 responses, byte-identical between `main` and the branch, ignoring `/text-all`'s `threads` value. Status codes match too.
* **2-minute soak at c=8:** 40% `/text` on rotating pages, 20% unique `/text`, 15% `/render` (PNG and JPEG), 15% repeat `/text-all`, 10% unique `/text-all`. 0 errors on both builds. `main` served 1,715 requests with a peak RSS of 63 MB. The branch served 9,924 with a peak of 77 MB, and RSS was flat (first-quarter max 75.7 MB, last-quarter max 73.2 MB).

## 7. Before/after across PRs #2–#6 (KHU-20)

**Date:** 2026-12-06. BEFORE = `938da453` (main before the merges; MuPDF pre-1.28.0 snapshot), AFTER = `90456a35` (PRs #2–#6; MuPDF 1.28.6), plus PyMuPDF 2.2 (MuPDF 1.28.6). One machine: Intel Xeon Platinum 8559C. Every process (library benchmarks, servers and the load generator) is pinned to CPUs 0,1, one physical core with SMT, because the VM autoscales between 2 and 4 vCPUs. Zig 0.15.2 `ReleaseFast`. Library cells are the median of 5 per-process medians with the order of the three implementations rotated every round; server cells are the median of 3 rounds with a fresh server each round. Full report with charts: `benchmarks/results/before_after_report.html`; raw data: `benchmarks/results/before_after_*.json`.

| Metric | BEFORE | AFTER | PyMuPDF | AFTER vs BEFORE |
|---|---:|---:|---:|---:|
| Open from memory, 6.9 MB PDF | 0.495 ms | **0.008 ms** | 0.075 ms | 61× |
| Text, one page (example.pdf p0) | **9.26 ms** | 9.40 ms | 10.5 ms | 0.98× |
| Text, all 72 pages, one thread | **662 ms** | 680 ms | 738 ms | 0.97× |
| Search "the", all 72 pages | **664 ms** | 684 ms | 744 ms | 0.97× |
| Render 2× + PNG, text page | 36.2 ms | **12.1 ms** (fast PNG) | 36.6 ms | 2.99× |
| Render 2× + PNG, mixed page | 60.9 ms | **31.6 ms** | 61.6 ms | 1.93× |
| Render 2× + PNG, photo page | 163 ms | **81.3 ms** | 152 ms | 2.00× |
| Image-heavy page, render 2× (no encode) | 85.3 ms | 78.8 ms | **75.5 ms** | 1.08× |
| All-page text, 72 pages | 666 ms (loop) | **371 ms** (batch, 2 threads) | 739 ms (loop) / 378 ms (2-process warm pool) | 1.79× |
| All-page render 1×, 72 pages | 944 ms (loop) | **580 ms** (batch, 2 threads) | 985 ms (loop) / 713 ms (2-process warm pool) | 1.63× |
| Server `/text`, repeat document, c=8 | 123 req/s | **698 req/s** | 97.7 req/s | 5.7× |
| Server `/text`, one-off documents, c=8 | 121 req/s | 121 req/s | 95.5 req/s | 1.00× |
| Server `/render` 2×, one-off documents, c=8 | 26.9 req/s | **47.0 req/s** | 25.2 req/s | 1.75× |
| Server, all 72 pages' text, one-off doc, c=1 | 1,092 ms (72× `/text`) | **378 ms** (`/text-all`) | 747 ms (`/text-all` loop) | 2.9× |
| Server CPU per `/text`, repeat / one-off | 13.6 / 13.4 ms | **0.9** / 13.5 ms | 17.4 / 17.4 ms | |
| Server peak RSS under load (2 workers) | **52 MB** | 59 MB | 282 MB | 0.88× |
| PyMuPDF parity rows (supported / partial / missing, of 188) | ≈ 48 / 27 / 113 | 87 / 22 / 79 | 188 / 0 / 0 | +39 supported |

* **Pixels:** all 124 pages of `example.pdf`, `text.pdf`, `images.pdf` and `image_heavy.pdf` render identically on BEFORE and AFTER (SHA-256 of the 2× pixmap). AFTER matches PyMuPDF on 123; page 15 of `example.pdf` differs in 854 pixels of one hairline row (max 17/255), on BEFORE too, so it is a compiler difference, not one of these PRs. `zig build test` on AFTER: 167/167 passed.
* **Regressions:** text extraction and search are 2–3% slower after the MuPDF bump (dense-text search +11%), consistent in every process; no PR touched that code. Render of vector/text pages is flat here (±1%; PR #5 measured ~+2% on another VM). Fast PNGs are bigger on text (+18%) and mixed (+8%) pages, 29% smaller on photo pages. AFTER's server peaks ~7 MB higher (document cache). One-off `/text-all` at c=8 has a higher p50 than PyMuPDF (2.9 vs 2.1 s) despite 25% more throughput, because each request takes both batch threads and the rest queue FIFO.
* **Caveats:** 2 vCPUs, so batch scaling stops at 2 threads and the load generator competes with the server for CPU. A warm PyMuPDF multiprocessing pool gets within 2% of `mupdf.batch` on text (378 vs 371 ms) but uses 159 MB vs 17 MB. The BEFORE parity count is a re-scoring of today's matrix against the old sources (`scripts/parity_counts_at.py` + 12 manual corrections), not a tracked number.

Reproduce (the harness compiles against the old commit too):

```bash
git worktree add --detach ../before 938da453
(cd ../before && git submodule update --init --recursive .context/mupdf)
cp benchmarks/before_after_bench.zig ../before/benchmarks/   # and append the bench-before-after step from build.zig
(cd ../before && zig build -Doptimize=ReleaseFast) && zig build -Doptimize=ReleaseFast
python3 benchmarks/make_corpus.py /tmp/corpus && python3 benchmarks/gen_image_corpus.py /tmp/corpus/image_heavy.pdf && cp examples/example.pdf /tmp/corpus/
python3 benchmarks/before_after.py --before ../before --after . --corpus /tmp/corpus --rounds 5 --json benchmarks/results/before_after_lib.json
python3 benchmarks/before_after_server.py --before ../before --after . --rounds 3 --json benchmarks/results/before_after_server.json
python3 scripts/parity_counts_at.py ../before --overrides benchmarks/results/parity_938da453_overrides.json --json benchmarks/results/parity_counts.json
python3 benchmarks/before_after_report.py --lib benchmarks/results/before_after_lib.json --server benchmarks/results/before_after_server.json \
    --parity benchmarks/results/parity_counts.json --out benchmarks/results/before_after_report.html
```

## How to reproduce

```bash
zig build -Doptimize=ReleaseFast
python3 -m venv /tmp/venv && /tmp/venv/bin/pip install -r benchmarks/requirements.txt

# 1. sequential (start both servers first)
./zig-out/bin/mupdf-server 8080 &
(cd benchmarks && /tmp/venv/bin/python -m uvicorn python_server:app --port 8081) &
/tmp/venv/bin/python benchmarks/benchmark.py

# 2. concurrency (starts and stops both servers itself; stop the ones above first)
/tmp/venv/bin/python benchmarks/concurrency_benchmark.py -n 48 --json /tmp/concurrency.json

# 3. in-process engine
/tmp/venv/bin/python benchmarks/engine_benchmark.py -n 50

# 4. PNG encoding (needs numpy + pillow for the corpus)
/tmp/venv/bin/python benchmarks/make_corpus.py
/tmp/venv/bin/python benchmarks/png_benchmark.py -n 30

# 5. whole-document batch (runs zig-out/bin/mupdf-batch-bench; PyMuPDF rows are skipped if it is not installed)
/tmp/venv/bin/python benchmarks/batch_benchmark.py -n 15 --json /tmp/batch.json

# 6. document cache: run each build pinned to 2 CPUs, the load generator on the others, then compare
taskset -c 0,1 ./zig-out/bin/mupdf-server 8080 --workers 2 &
taskset -c 2,3 /tmp/venv/bin/python benchmarks/loadgen.py http://127.0.0.1:8080 /text -c 1,8 -n 256 -f page=0
taskset -c 2,3 /tmp/venv/bin/python benchmarks/loadgen.py http://127.0.0.1:8080 /text-all -c 1,4 -n 24
taskset -c 2,3 /tmp/venv/bin/python benchmarks/loadgen.py http://127.0.0.1:8080 /render -c 1,8 -n 64 -f page=0 -f scale=2
```
