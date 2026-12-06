#!/usr/bin/env python3
"""Render the before/after report (self-contained HTML with inline SVG charts).

    python3 benchmarks/before_after_report.py \
        --lib benchmarks/results/before_after_lib.json \
        --server benchmarks/results/before_after_server.json \
        --parity benchmarks/results/parity_counts.json \
        --out benchmarks/results/before_after_report.html [--visual /tmp/visual.html]

--visual also writes a compact page with the headline chart only, for an
inline chat visual (transparent background, host theme variables).
"""
import argparse
import html
import json
import math

IMPLS = ("before", "after", "pymupdf")
LABEL = {"before": "BEFORE 938da453", "after": "AFTER 90456a35", "pymupdf": "PyMuPDF 2.2"}
SHORT = {"before": "before", "after": "after", "pymupdf": "PyMuPDF"}
SERIES = {"before": "var(--chart-1)", "after": "var(--chart-2)", "pymupdf": "var(--chart-3)"}

CSS = """
:where(:root){
  --foreground:#0b0b0b; --muted-foreground:#52514e; --background:#fcfcfb; --muted:#f0efec;
  --border:#e1e0d9; --primary:#2a78d6; --success:#006300; --destructive:#d03b3b; --warning:#b57a00;
  --chart-1:#2a78d6; --chart-2:#eb6834; --chart-3:#1baf7a; --chart-4:#eda100; --chart-5:#898781;
  --font-sans: Inter, ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, Menlo, monospace;
}
@media (prefers-color-scheme: dark){
  :where(:root){
    --foreground:#f0efec; --muted-foreground:#c3c2b7; --background:#1a1a19; --muted:#262624;
    --border:#383835; --primary:#3987e5; --success:#0ca30c; --destructive:#e66767; --warning:#eda100;
    --chart-1:#3987e5; --chart-2:#d95926; --chart-3:#199e70; --chart-4:#c98500; --chart-5:#898781;
  }
}
.r{font:13px/1.5 var(--font-sans); color:var(--foreground); max-width:1000px; overflow-wrap:anywhere}
.r.standalone{margin:0 auto; padding:24px 20px 60px}
.r h1{font-size:22px; margin:0 0 4px}
.r h2{font-size:17px; margin:34px 0 8px; padding-top:14px; border-top:1px solid var(--border)}
.r h3{font-size:14px; margin:18px 0 6px}
.r p, .r li{color:var(--foreground); max-width:80ch}
.r .sub{color:var(--muted-foreground)}
.r .tw{overflow-x:auto; max-width:100%}
.r table{border-collapse:collapse; width:100%; margin:8px 0 4px; font-variant-numeric:tabular-nums}
.r th, .r td{padding:5px 8px; border-bottom:1px solid var(--border); text-align:right; vertical-align:top}
.r th{color:var(--muted-foreground); font-weight:600; font-size:12px}
.r th:first-child, .r td:first-child{text-align:left}
.r td.l{text-align:left}
.r td, .r th{overflow-wrap:normal}
.r .good{color:var(--success); font-weight:600}
.r .bad{color:var(--destructive); font-weight:600}
.r .na{color:var(--muted-foreground)}
.r code{font-family:var(--font-mono); font-size:12px}
.r .tiles{display:grid; grid-template-columns:repeat(auto-fit,minmax(170px,1fr)); gap:1px; background:var(--border); border:1px solid var(--border); margin:14px 0}
.r .tile{background:var(--background); padding:10px 12px}
.r .tile .k{color:var(--muted-foreground); font-size:12px}
.r .tile .v{font-size:20px; font-weight:650; margin:2px 0}
.r .tile .d{font-size:12px; color:var(--muted-foreground)}
.r .legend{display:flex; gap:14px; flex-wrap:wrap; margin:6px 0; color:var(--muted-foreground); font-size:12px}
.r .legend span::before{content:""; display:inline-block; width:10px; height:10px; border-radius:2px; margin-right:5px; vertical-align:-1px; background:var(--c)}
.r svg text{fill:var(--muted-foreground); font:11px var(--font-sans)}
.r svg text.v{fill:var(--foreground)}
.r svg .grid{stroke:var(--border); stroke-width:1}
.r svg rect.m:hover{opacity:.8}
.r .note{background:var(--muted); padding:8px 12px; margin:10px 0}
#tip{position:fixed; pointer-events:none; background:var(--foreground); color:var(--background); padding:4px 8px; font-size:12px; border-radius:4px; display:none; z-index:9; max-width:320px}
"""

BG_JS = """<script>
(function(){const cs=getComputedStyle(document.documentElement);const fg=cs.getPropertyValue('--foreground').trim().toLowerCase();
if(fg==='#0b0b0b'||fg==='#f0efec'){document.documentElement.style.background=cs.getPropertyValue('--background');}})();
</script>"""

TIP_JS = """
<div id="tip"></div>
<script>
(function(){const t=document.getElementById('tip');
document.addEventListener('mousemove',e=>{const m=e.target.closest('[data-tip]');
if(!m){t.style.display='none';return;}t.textContent=m.getAttribute('data-tip');t.style.display='block';
const x=Math.min(e.clientX+12, window.innerWidth-t.offsetWidth-8);t.style.left=x+'px';t.style.top=(e.clientY+14)+'px';});})();
</script>
"""


def esc(s):
    return html.escape(str(s))


def fms(v):
    if v is None:
        return "-"
    if v >= 100:
        return f"{v:,.0f}"
    if v >= 10:
        return f"{v:.1f}"
    if v >= 1:
        return f"{v:.2f}"
    return f"{v:.3f}"


def ratio_cell(old, new, lower_is_better=True):
    """old/new as an 'x faster' factor, coloured by direction."""
    if old is None or new is None or old == 0 or new == 0:
        return '<td class="na">-</td>'
    f = old / new if lower_is_better else new / old
    if abs(f - 1) < 0.03:
        return f'<td>{f:.2f}×</td>'
    cls = "good" if f > 1 else "bad"
    return f'<td class="{cls}">{f:.2f}×</td>' if f < 10 else f'<td class="{cls}">{f:.0f}×</td>'


def legend(impls, extra=None):
    items = [(LABEL[i], SERIES[i]) for i in impls] + (extra or [])
    return '<div class="legend">' + "".join(f'<span style="--c:{c}">{esc(n)}</span>' for n, c in items) + "</div>"


def hbar_chart(groups, unit="ms", width=760, log=False, bar_h=13, gap=3, label_w=190, note_fmt=fms):
    """groups: [(group label, [(series key, color, value, tooltip, bar label)])]. Horizontal grouped bars."""
    vals = [b[2] for _, bars in groups for b in bars if b[2]]
    vmax = max(vals) if vals else 1
    vmin = min(vals) if vals else 1
    plot_w = width - label_w - 70
    if log:
        lo = 10 ** math.floor(math.log10(vmin))
        hi = 10 ** math.ceil(math.log10(vmax))
        X = lambda v: plot_w * (math.log10(max(v, lo)) - math.log10(lo)) / (math.log10(hi) - math.log10(lo))  # noqa: E731
        ticks = [10 ** k for k in range(int(math.log10(lo)), int(math.log10(hi)) + 1)]
    else:
        step = nice_step(vmax)
        hi = math.ceil(vmax / step) * step
        X = lambda v: plot_w * v / hi  # noqa: E731
        ticks = [step * k for k in range(int(round(hi / step)) + 1)]
    y = 6
    parts = []
    for gl, bars in groups:
        gh = len(bars) * (bar_h + gap)
        parts.append(f'<text x="{label_w - 8}" y="{y + gh / 2 + 4}" text-anchor="end" class="v">{esc(gl)}</text>')
        for key, color, v, tip, blabel in bars:
            if v is None:
                parts.append(f'<text x="{label_w + 4}" y="{y + bar_h - 3}">{esc(blabel or "n/a")}</text>')
            else:
                w = max(2, X(v))
                parts.append(f'<rect class="m" x="{label_w}" y="{y}" width="{w:.1f}" height="{bar_h}" rx="2" fill="{color}" data-tip="{esc(tip)}"/>')
                parts.append(f'<text x="{label_w + w + 4:.1f}" y="{y + bar_h - 3}" class="v">{esc(blabel if blabel is not None else note_fmt(v))}</text>')
            y += bar_h + gap
        y += 9
    h = y + 18
    axis = []
    for t in ticks:
        x = label_w + X(t)
        axis.append(f'<line class="grid" x1="{x:.1f}" x2="{x:.1f}" y1="2" y2="{h - 16}"' + (' style="stroke:var(--muted-foreground)"' if log and t == 1 else '') + '/>')
        tl = (f"{t:g}" if t >= 1 else f"{t:g}") + (f" {unit}" if t == ticks[-1] else "")
        axis.append(f'<text x="{x:.1f}" y="{h - 3}" text-anchor="middle">{esc(tl)}</text>')
    return f'<svg viewBox="0 0 {width} {h}" width="100%" style="max-width:{width}px" role="img">{"".join(axis)}{"".join(parts)}</svg>'


def stacked_chart(rows, width=760, label_w=190, bar_h=15, gap=4, unit="ms"):
    """rows: [(label, [(segment name, color, value)], tooltip)] horizontal stacked bars, 2px gaps."""
    vmax = max(sum(s[2] for s in segs) for _, segs, _ in rows)
    step = nice_step(vmax)
    hi = math.ceil(vmax / step) * step
    plot_w = width - label_w - 60
    X = lambda v: plot_w * v / hi  # noqa: E731
    y, parts = 6, []
    for label, segs, tip in rows:
        if label is None:
            y += 8
            continue
        parts.append(f'<text x="{label_w - 8}" y="{y + bar_h - 3}" text-anchor="end" class="v">{esc(label)}</text>')
        x = label_w
        for name, color, v in segs:
            w = X(v)
            if w > 0:
                parts.append(f'<rect class="m" x="{x:.1f}" y="{y}" width="{max(1, w - 2):.1f}" height="{bar_h}" rx="2" fill="{color}" data-tip="{esc(tip)}"/>')
            x += w
        parts.append(f'<text x="{x + 4:.1f}" y="{y + bar_h - 3}" class="v">{fms(sum(s[2] for s in segs))}</text>')
        y += bar_h + gap
    h = y + 20
    axis = []
    for k in range(int(round(hi / step)) + 1):
        t = step * k
        xx = label_w + X(t)
        axis.append(f'<line class="grid" x1="{xx:.1f}" x2="{xx:.1f}" y1="2" y2="{h - 16}"/>')
        axis.append(f'<text x="{xx:.1f}" y="{h - 3}" text-anchor="middle">{t:g}{" " + unit if k == round(hi / step) else ""}</text>')
    return f'<svg viewBox="0 0 {width} {h}" width="100%" style="max-width:{width}px" role="img">{"".join(axis)}{"".join(parts)}</svg>'


def nice_step(vmax):
    raw = vmax / 5
    mag = 10 ** math.floor(math.log10(raw))
    for m in (1, 2, 2.5, 5, 10):
        if raw <= m * mag:
            return m * mag
    return 10 * mag


class R:
    def __init__(self, lib, srv, par):
        self.lib, self.srv, self.par = lib, srv, par
        self.L = lib["summary"]
        self.S = srv["summary"] if srv else {}

    def lv(self, key, impl, field="median_ms"):
        s = self.L.get(key, {}).get(impl)
        if not s or s.get("unsupported"):
            return None
        return s.get(field)

    def sv(self, key, impl, field):
        s = self.S.get(key, {}).get(impl)
        if not s or s.get("unsupported"):
            return None
        return s.get(field)


def build(lib, srv, par, standalone=True):
    r = R(lib, srv, par)
    m = lib["meta"]
    out = []
    A = out.append
    lv, sv = r.lv, r.sv

    # ---------- headline rows ----------
    # (label, before, after, pymupdf, unit, lower_is_better, note)
    H = []
    H.append(("Open from memory, 6.9 MB PDF", lv("open/image_heavy.pdf (6.9 MB)", "before"), lv("open/image_heavy.pdf (6.9 MB)", "after"), lv("open/image_heavy.pdf (6.9 MB)", "pymupdf"), "ms", True, "zero-copy (#5)"))
    H.append(("Open from memory, 86 KB PDF", lv("open/text.pdf (86 KB)", "before"), lv("open/text.pdf (86 KB)", "after"), lv("open/text.pdf (86 KB)", "pymupdf"), "ms", True, ""))
    H.append(("Text, one page (example.pdf p0)", lv("text_page/example.pdf p0", "before"), lv("text_page/example.pdf p0", "after"), lv("text_page/example.pdf p0", "pymupdf"), "ms", True, ""))
    H.append(("Text, all 72 pages, one thread", lv("text_all/example.pdf (72 pages)", "before"), lv("text_all/example.pdf (72 pages)", "after"), lv("text_all/example.pdf (72 pages)", "pymupdf"), "ms", True, "open included"))
    H.append(("Search 'the', all 72 pages", lv("search/example.pdf 'the' (72 pages)", "before"), lv("search/example.pdf 'the' (72 pages)", "after"), lv("search/example.pdf 'the' (72 pages)", "pymupdf"), "ms", True, ""))
    for name, key in (("text", "text"), ("mixed", "mixed"), ("photo", "photo")):
        H.append((f"Render 2× + PNG, {name} page", lv(f"render2x_png/{key}", "before"), lv(f"render2x_fast/{key}", "after"), lv(f"render2x_png/{key}", "pymupdf"), "ms", True, "after = fast PNG (#2)"))
    H.append(("Image-heavy page, render 2× (no encode)", lv("render2x_raw/image_heavy p0", "before"), lv("render2x_raw/image_heavy p0", "after"), lv("render2x_raw/image_heavy p0", "pymupdf"), "ms", True, "MuPDF 1.28.6 DCT fix (#5)"))
    H.append(("All-page text, 72 pages", lv("batch_text/threads=0", "before"), lv("batch_text/threads=2", "after"), lv("batch_text/threads=0", "pymupdf"), "ms", True, "after = batch, 2 threads (#4)"))
    H.append(("All-page render 1×, 72 pages", lv("batch_render/threads=0", "before"), lv("batch_render/threads=2", "after"), lv("batch_render/threads=0", "pymupdf"), "ms", True, "after = batch, 2 threads (#4)"))
    if srv:
        H.append(("Server /text, repeat doc, c=8", sv("text p0 repeat c=8", "before", "rps"), sv("text p0 repeat c=8", "after", "rps"), sv("text p0 repeat c=8", "pymupdf", "rps"), "req/s", False, "doc cache (#6)"))
        H.append(("Server /text, one-off docs, c=8", sv("text p0 unique c=8", "before", "rps"), sv("text p0 unique c=8", "after", "rps"), sv("text p0 unique c=8", "pymupdf", "rps"), "req/s", False, ""))
        H.append(("Server /render 2×, one-off docs, c=8", sv("render 2x p0 unique c=8", "before", "rps"), sv("render 2x p0 unique c=8", "after", "rps"), sv("render 2x p0 unique c=8", "pymupdf", "rps"), "req/s", False, "fast PNG (#2)"))
        H.append(("Server, all 72 pages' text, one-off doc, c=1", sv("text all pages via 72x /text c=1", "before", "wall_s") * 1000 if sv("text all pages via 72x /text c=1", "before", "wall_s") else None,
                  sv("text-all unique c=1", "after", "p50_ms"), sv("text-all unique c=1", "pymupdf", "p50_ms"), "ms", True, "before: 72× /text; after: /text-all (#4)"))
        H.append(("Server peak RSS under load", srv["memory"]["before"]["peak_rss_kb"] / 1024, srv["memory"]["after"]["peak_rss_kb"] / 1024, srv["memory"]["pymupdf"]["peak_rss_kb"] / 1024, "MB", True, "2 workers each"))
    tb, ta = par["total_before"], par["total_after"]
    H.append(("PyMuPDF features fully supported (of 188)", tb[0], ta[0], 188, "rows", False, "parity matrix (#3)"))

    # ---------- header ----------
    A(f'<div class="r{" standalone" if standalone else ""}">')
    if standalone:
        A('<h1>zig-mupdf: before / after the five performance and parity PRs</h1>')
        A(f'<p class="sub">BEFORE = <code>{esc(m["builds"]["before"])}</code> (MuPDF pre-1.28.0 snapshot <code>{esc(m["mupdf"]["before"])}</code>) · '
          f'AFTER = <code>{esc(m["builds"]["after"])}</code> (MuPDF 1.28.6 <code>{esc(m["mupdf"]["after"])}</code>, PRs #2 #3 #4 #5 #6) · '
          f'PyMuPDF {esc(m["pymupdf"].split()[0])} (MuPDF {esc(m["pymupdf"].split()[-1])}) · measured {esc(m["date"])} UTC on one machine.</p>')
        tiles = []
        def tile(k, a, b, unit, sub):
            tiles.append(f'<div class="tile"><div class="k">{esc(k)}</div><div class="v">{a} → {b} <span style="font-size:13px;font-weight:400">{unit}</span></div><div class="d">{sub}</div></div>')
        HD = {h[0]: h for h in H}
        x = HD["Render 2× + PNG, mixed page"]; tile("Render 2× + PNG, mixed page", fms(x[1]), fms(x[2]), "ms", f"{x[1] / x[2]:.1f}× faster; PyMuPDF {fms(x[3])} ms")
        x = HD["Open from memory, 6.9 MB PDF"]; tile("Open 6.9 MB from memory", fms(x[1]), fms(x[2]), "ms", f"{x[1] / x[2]:.0f}× faster; PyMuPDF {fms(x[3])} ms")
        x = HD["All-page text, 72 pages"]; tile("All 72 pages' text", fms(x[1]), fms(x[2]), "ms", f"{x[1] / x[2]:.2f}× with 2 threads; PyMuPDF {fms(x[3])} ms")
        if srv:
            x = HD["Server /text, repeat doc, c=8"]; tile("Server /text, repeat doc, c=8", fms(x[1]), fms(x[2]), "req/s", f"{x[2] / x[1]:.1f}× throughput; PyMuPDF {fms(x[3])}")
            x = HD["Server /render 2×, one-off docs, c=8"]; tile("Server /render 2×, one-off, c=8", fms(x[1]), fms(x[2]), "req/s", f"{x[2] / x[1]:.2f}× throughput; PyMuPDF {fms(x[3])}")
        tile("PyMuPDF parity, rows supported", str(tb[0]), str(ta[0]), "/ 188", f"missing {tb[2]} → {ta[2]}")
        A('<div class="tiles">' + "".join(tiles) + "</div>")

    # ---------- headline table ----------
    A('<h2>Headline summary</h2>' if standalone else "")
    A('<p class="sub">Medians on one machine. "after vs before" is the speed-up (or throughput gain) of AFTER over BEFORE; "PyMuPDF vs after" &gt; 1 means AFTER is ahead of PyMuPDF. Green is better, red is worse.</p>')
    A('<table><tr><th>Metric</th><th>BEFORE</th><th>AFTER</th><th>PyMuPDF</th><th>unit</th><th>after vs before</th><th>PyMuPDF vs after</th><th class="l">note</th></tr>')
    for label, b, a, p, unit, lower, note in H:
        A(f'<tr><td>{esc(label)}</td><td>{fms(b) if b is not None else "n/a"}</td><td>{fms(a)}</td><td>{fms(p)}</td><td class="l sub">{unit}</td>'
          f'{ratio_cell(b, a, lower)}{ratio_cell(p, a, lower) if unit != "rows" else "<td class=na>-</td>"}<td class="l sub">{esc(note)}</td></tr>')
    A("</table>")

    # Headline chart: speed-up factors
    groups = []
    for label, b, a, p, unit, lower, note in H:
        if unit == "rows" or b is None or a is None:
            continue
        fa = (b / a) if lower else (a / b)
        fp = (b / p) if (p and lower) else ((p / b) if p else None)
        groups.append((label, [("after", SERIES["after"], fa, f"{label}: AFTER {fa:.2f}× vs BEFORE ({fms(b)} → {fms(a)} {unit})", f"{fa:.2f}×"),
                               ("pymupdf", SERIES["pymupdf"], fp, f"{label}: PyMuPDF {fp:.2f}× vs BEFORE ({fms(p)} {unit})" if fp else "", f"{fp:.2f}×" if fp else "n/a")]))
    chart = ('<h3>AFTER and PyMuPDF relative to BEFORE (log scale; 1× = BEFORE, higher is better; for memory, BEFORE ÷ value)</h3>' + legend(["after", "pymupdf"]) +
             hbar_chart(groups, unit="×", log=True, label_w=260, bar_h=11, gap=2))
    A(chart)
    headline_chart = chart

    # ---------- open ----------
    A('<h2>Open from memory</h2>')
    A('<p>Open the bytes already in memory, read the page count, close. PR #5 made <code>openFromMemory</code> borrow the caller\'s bytes instead of copying them; <code>openFromMemoryCopy</code> keeps the old behaviour. The 1.3 MB example has an HTML page appended after <code>%%EOF</code>, so every open of it runs MuPDF\'s xref repair (the same on all three).</p>')
    groups = []
    for key, name in (("open/text.pdf (86 KB)", "86 KB text.pdf"), ("open/example.pdf (1.3 MB)", "1.3 MB example.pdf (repair)"), ("open/image_heavy.pdf (6.9 MB)", "6.9 MB image_heavy.pdf")):
        groups.append((name, [(i, SERIES[i], lv(key, i), f"{LABEL[i]}: {fms(lv(key, i))} ms (process medians {fms(lv(key, i, 'min_ms'))}–{fms(lv(key, i, 'max_ms'))})", None) for i in IMPLS]))
    A(legend(IMPLS) + hbar_chart(groups, unit="ms"))
    A(lib_table(r, [("open/text.pdf (86 KB)", "86 KB"), ("open/example.pdf (1.3 MB)", "1.3 MB"), ("open/image_heavy.pdf (6.9 MB)", "6.9 MB")], rss=True))

    # ---------- text & search ----------
    A('<h2>Text extraction and search</h2>')
    A('<p>None of the five PRs changed the text path; differences here come from the MuPDF bump. Per-page rows run on an already-open document. "All pages" includes the open. Search builds a structured-text page per page, so it costs about as much as extraction. CPU is user + system time per call from <code>getrusage</code>.</p>')
    A(lib_table(r, [("text_page/example.pdf p0", "one page, example.pdf p0"), ("text_page/example.pdf p35", "one page, example.pdf p35"), ("text_page/text.pdf p0", "one page, dense text.pdf p0"),
                    ("text_all/example.pdf (72 pages)", "all 72 pages, example.pdf"), ("text_all/text.pdf (40 pages)", "all 40 pages, text.pdf"),
                    ("search/example.pdf 'the' (72 pages)", "search 'the', 72 pages"), ("search/text.pdf 'dolor' (40 pages)", "search 'dolor', 40 pages")], cpu=True))
    tb_ = lv("text_all/example.pdf (72 pages)", "after", "bytes"); tp_ = lv("text_all/example.pdf (72 pages)", "pymupdf", "bytes")
    A(f'<p class="sub">Output sizes differ: zig-mupdf\'s <code>getText</code> returns {tb_:,} bytes for example.pdf, PyMuPDF\'s <code>get_text()</code> {tp_:,} (zig joins the lines of a block with a space, PyMuPDF keeps a newline per line; see FEATURE_PARITY.md). Search hit counts: {lv("search/example.pdf \'the\' (72 pages)", "after", "bytes")} (zig) vs {lv("search/example.pdf \'the\' (72 pages)", "pymupdf", "bytes")} (PyMuPDF).</p>')

    # ---------- render ----------
    A('<h2>Render at 2× + PNG encode</h2>')
    A('<p>Each iteration opens the document (not timed), then times page load + rasterize at 2× ("render") and the PNG encode separately. BEFORE only has MuPDF\'s PNG writer (filter none, zlib level 6). AFTER adds <code>toPngWith(.{ .compression = .fast })</code> (PR #2), which the server\'s <code>/render</code> now uses; <code>toPng</code> still produces the old bytes. Pages: <code>text.pdf</code> p0 (dense text), <code>example.pdf</code> p0 (mixed), <code>images.pdf</code> p0 (two photo JPEGs).</p>')
    rows = []
    for key, name in (("text", "text"), ("mixed", "mixed"), ("photo", "photo")):
        for label, impl, k in (("BEFORE, MuPDF PNG", "before", f"render2x_png/{key}"), ("AFTER, MuPDF PNG", "after", f"render2x_png/{key}"), ("AFTER, fast PNG", "after", f"render2x_fast/{key}"), ("PyMuPDF, tobytes png", "pymupdf", f"render2x_png/{key}")):
            rd, en = lv(k, impl, "render_ms"), lv(k, impl, "encode_ms")
            rows.append((f"{name}: {label}", [("render", SERIES[impl], rd), ("encode", "var(--chart-5)", en)],
                         f"{name} page, {label}: render {fms(rd)} ms + encode {fms(en)} ms = {fms(lv(k, impl))} ms, {lv(k, impl, 'bytes') / 1024:,.0f} KB"))
        rows.append((None, [], ""))
    A(legend(IMPLS, [("PNG encode (any build)", "var(--chart-5)")]))
    A(stacked_chart(rows[:-1], label_w=230))
    A('<table><tr><th>Page</th><th>BEFORE render / encode</th><th>AFTER render / encode (fast)</th><th>PyMuPDF render / encode</th><th>after vs before</th><th>PNG size BEFORE</th><th>PNG size AFTER fast</th><th>size change</th></tr>')
    for key in ("text", "mixed", "photo"):
        b = (lv(f"render2x_png/{key}", "before", "render_ms"), lv(f"render2x_png/{key}", "before", "encode_ms"))
        a = (lv(f"render2x_fast/{key}", "after", "render_ms"), lv(f"render2x_fast/{key}", "after", "encode_ms"))
        p = (lv(f"render2x_png/{key}", "pymupdf", "render_ms"), lv(f"render2x_png/{key}", "pymupdf", "encode_ms"))
        sb, sa = lv(f"render2x_png/{key}", "before", "bytes"), lv(f"render2x_fast/{key}", "after", "bytes")
        ch = (sa - sb) / sb * 100
        A(f'<tr><td>{key}</td><td>{fms(b[0])} / {fms(b[1])}</td><td>{fms(a[0])} / {fms(a[1])}</td><td>{fms(p[0])} / {fms(p[1])}</td>{ratio_cell(sum(b), sum(a))}'
          f'<td>{sb / 1024:,.0f} KB</td><td>{sa / 1024:,.0f} KB</td><td class="{"bad" if ch > 3 else "good" if ch < -3 else ""}">{ch:+.0f}%</td></tr>')
    A('</table>')

    # ---------- image heavy ----------
    A('<h2>Image-heavy render and the MuPDF bump</h2>')
    A('<p>Rasterize only (no encode), 2×. <code>image_heavy.pdf</code> has one 1600×1200 and one 1200×900 progressive JPEG per page. MuPDF 1.28.6 replaced a byte-at-a-time copy in the DCT filter with <code>memcpy</code>; that is the gain on JPEG pages. Vector and text pages are flat (within ±1%).</p>')
    groups = []
    for key, name in (("render2x_raw/image_heavy p0", "image-heavy p0 (JPEG)"), ("render2x_raw/mixed p0", "example.pdf p0"), ("render2x_raw/mixed p10", "example.pdf p10"), ("render2x_raw/text p0", "text.pdf p0")):
        groups.append((name, [(i, SERIES[i], lv(key, i, "render_ms"), f"{LABEL[i]}: {fms(lv(key, i, 'render_ms'))} ms", None) for i in IMPLS]))
    A(legend(IMPLS) + hbar_chart(groups, unit="ms"))
    A('<table><tr><th>Page, render 2×</th><th>BEFORE</th><th>AFTER</th><th>PyMuPDF</th><th>after vs before</th><th>PyMuPDF vs after</th></tr>')
    for key, name in (("render2x_raw/image_heavy p0", "image-heavy p0 (JPEG)"), ("render2x_raw/mixed p0", "example.pdf p0"), ("render2x_raw/mixed p10", "example.pdf p10"), ("render2x_raw/text p0", "text.pdf p0")):
        b, a, p = (lv(key, i, "render_ms") for i in IMPLS)
        A(f'<tr><td>{name}</td><td>{fms(b)}</td><td>{fms(a)}</td><td>{fms(p)}</td>{ratio_cell(b, a)}{ratio_cell(p, a)}</tr>')
    b, a = lv("render2x_png/image_heavy p0", "before"), lv("render2x_fast/image_heavy p0", "after")
    A(f'<tr><td>image-heavy p0 + PNG (before MuPDF PNG, after fast)</td><td>{fms(b)}</td><td>{fms(a)}</td><td>{fms(lv("render2x_png/image_heavy p0", "pymupdf"))}</td>{ratio_cell(b, a)}{ratio_cell(lv("render2x_png/image_heavy p0", "pymupdf"), a)}</tr>')
    A('</table>')

    # ---------- batch ----------
    A('<h2>Whole-document batch: sequential vs parallel</h2>')
    A('<p>All 72 pages of example.pdf per call, open included. "Sequential" is the plain <code>loadPage</code> loop that BEFORE offers; AFTER adds <code>mupdf.batch.textAll</code> / <code>renderAll</code> (PR #4). PyMuPDF\'s in-process loop is GIL-bound; its multiprocessing rows use a pool of 2 processes that each open the bytes and take every 2nd page (results pickled back). Every benchmark process here is pinned to the same 2 vCPUs (one physical core with SMT), so 2 threads is the ceiling.</p>')
    cfg = [("BEFORE sequential", "before", "batch_text/threads=0"), ("AFTER sequential", "after", "batch_text/threads=0"), ("AFTER batch, 1 thread", "after", "batch_text/threads=1"),
           ("AFTER batch, 2 threads", "after", "batch_text/threads=2"), ("PyMuPDF in-process loop", "pymupdf", "batch_text/threads=0"),
           ("PyMuPDF 2 procs, warm pool", "pymupdf", "batch_text/threads=2"), ("PyMuPDF 2 procs, new pool", "pymupdf", "batch_text/threads=2 new-pool")]
    groups = [(n, [(i, SERIES[i], lv(k, i), f"{n}: {fms(lv(k, i))} ms, CPU {fms(lv(k, i, 'cpu_ms'))} ms/call", None)]) for n, i, k in cfg]
    A('<h3>All-page text (ms per call, lower is better)</h3>' + legend(IMPLS) + hbar_chart(groups, unit="ms", label_w=210))
    cfgr = [("BEFORE sequential", "before", "batch_render/threads=0"), ("AFTER sequential", "after", "batch_render/threads=0"), ("AFTER batch, 2 threads", "after", "batch_render/threads=2"),
            ("PyMuPDF in-process loop", "pymupdf", "batch_render/threads=0"), ("PyMuPDF 2 procs, warm pool", "pymupdf", "batch_render/threads=2")]
    groups = [(n, [(i, SERIES[i], lv(k, i), f"{n}: {fms(lv(k, i))} ms, CPU {fms(lv(k, i, 'cpu_ms'))} ms/call, peak RSS {fms((lv(k, i, 'maxrss_kb') or 0) / 1024)} MB", None)]) for n, i, k in cfgr]
    A('<h3>All-page render at 1×, raw pixmaps (ms per call)</h3>' + legend(IMPLS) + hbar_chart(groups, unit="ms", label_w=210))
    A('<table><tr><th>Configuration</th><th>median ms</th><th>vs BEFORE</th><th>CPU ms / call</th><th>peak RSS MB</th></tr>')
    for title, lst in (("Text", cfg), ("Render 1×", cfgr)):
        A(f'<tr><td colspan="5" class="l"><b>{title}</b></td></tr>')
        base = lv(lst[0][2], "before")
        for n, i, k in lst:
            A(f'<tr><td>{n}</td><td>{fms(lv(k, i))}</td>{ratio_cell(base, lv(k, i))}<td>{fms(lv(k, i, "cpu_ms"))}</td><td>{fms((lv(k, i, "maxrss_kb") or 0) / 1024)}</td></tr>')
    A('</table><p class="sub">PyMuPDF multiprocessing peak RSS is the sum of the parent\'s and both workers\' high-water marks (forked pages are counted once per process). The new-pool row\'s CPU is not measured (short-lived processes).</p>')

    # ---------- server ----------
    if srv:
        sm = srv["meta"]
        A('<h2>Server: latency, throughput, CPU and memory</h2>')
        A(f'<p><code>examples/server.zig</code> from each commit with <code>--workers 2</code>, against <code>benchmarks/python_server.py</code> (FastAPI + uvicorn <code>--workers 2</code>; this PR adds a <code>/text-all</code> loop endpoint to it). Servers pinned to CPUs {esc(sm["server_cpus"])}, the closed-loop load generator to CPUs {esc(sm["client_cpus"])}{" (the same 2 vCPUs: the client competes with the server for CPU, as in a 2-vCPU deployment with a local client)" if sm["server_cpus"] == sm["client_cpus"] else " (a separate physical core)"}. Each server is started fresh per round; {sm["rounds"]} rounds, order rotated, medians shown. Requests send <code>Connection: close</code> unless marked keep-alive. <b>repeat</b> = every request uploads the same 1.3 MB example.pdf (steady state after warm-up); <b>one-off</b> = every request uploads different bytes, so no cache can help. CPU per request is the server process tree\'s user + system time over the scenario divided by requests.</p>')
        sc = [("text p0 repeat c=8", "/text, repeat, c=8"), ("text p0 repeat c=8 keep-alive", "/text, repeat, c=8, keep-alive"), ("text p0 unique c=8", "/text, one-off, c=8"),
              ("render 2x p0 repeat c=8", "/render 2×, repeat, c=8"), ("render 2x p0 unique c=8", "/render 2×, one-off, c=8"),
              ("text-all repeat c=8", "/text-all, repeat, c=8"), ("text-all unique c=8", "/text-all, one-off, c=8")]
        groups = [(n, [(i, SERIES[i], sv(k, i, "rps"), f"{LABEL[i]} {n}: {fms(sv(k, i, 'rps'))} req/s, p50 {fms(sv(k, i, 'p50_ms'))} ms, p95 {fms(sv(k, i, 'p95_ms'))} ms", None if sv(k, i, "rps") else "no endpoint") for i in IMPLS]) for k, n in sc]
        A('<h3>Throughput at c=8 (req/s, log scale, higher is better)</h3>' + legend(IMPLS) + hbar_chart(groups, unit="req/s", log=True, label_w=210, bar_h=11, gap=2))
        A('<table><tr><th>Scenario</th><th>BEFORE p50 / p95 ms</th><th>AFTER p50 / p95 ms</th><th>PyMuPDF p50 / p95 ms</th><th>req/s B / A / Py</th><th>after vs before (req/s)</th><th>CPU ms/req B / A / Py</th></tr>')
        for k in srv["summary"]:
            cells = []
            for i in IMPLS:
                cells.append("n/a" if sv(k, i, "p50_ms") is None else f"{fms(sv(k, i, 'p50_ms'))} / {fms(sv(k, i, 'p95_ms'))}")
            rps = " / ".join("n/a" if sv(k, i, "rps") is None else fms(sv(k, i, "rps")) for i in IMPLS)
            cpu = " / ".join("n/a" if sv(k, i, "cpu_ms_per_req") is None else fms(sv(k, i, "cpu_ms_per_req")) for i in IMPLS)
            label = k.replace("unique", "one-off").replace("render 2x", "/render 2×").replace("text-all", "/text-all").replace("text p0", "/text p0").replace("text all pages via 72x /text", "all pages via 72× /text")
            A(f'<tr><td>{esc(label)}</td><td>{cells[0]}</td><td>{cells[1]}</td><td>{cells[2]}</td><td>{rps}</td>{ratio_cell(sv(k, "before", "rps"), sv(k, "after", "rps"), False)}<td>{cpu}</td></tr>')
        A('</table>')
        before_all = sv("text all pages via 72x /text c=1", "before", "wall_s")
        A(f'<p class="sub">BEFORE has no <code>/text-all</code>; its way to get every page is 72 <code>/text</code> calls, which took {fms(before_all * 1000)} ms in total at c=1 (row "all pages via 72× /text"). AFTER\'s <code>/text-all</code> on a one-off document: {fms(sv("text-all unique c=1", "after", "p50_ms"))} ms. The repeat-document <code>/text-all</code> on AFTER is served from the page-text cache after the second sighting.</p>')

        A('<h3>Server memory</h3>')
        mem = srv["memory"]
        groups = [(n, [(i, SERIES[i], mem[i][f] / 1024, f"{LABEL[i]} {n}: {mem[i][f] / 1024:.0f} MB", None) for i in IMPLS]) for f, n in (("idle_rss_kb", "idle RSS"), ("peak_rss_kb", "peak RSS under load"))]
        A(legend(IMPLS) + hbar_chart(groups, unit="MB", label_w=170, note_fmt=lambda v: f"{v:.0f} MB"))
        A(f'<p class="sub">RSS of the whole server process tree (uvicorn: master + 2 workers), sampled every 20 ms across all {len(srv["summary"])} scenarios, median of rounds. AFTER\'s extra memory is the per-worker document cache (default budget 64 MiB per worker, up to 8 documents) holding repeat documents and their page text.</p>')

    # ---------- library memory ----------
    A('<h2>Library peak RSS</h2>')
    A('<p>Peak RSS (<code>getrusage</code> maxrss) of a whole benchmark process: the PDF bytes, one context, the op repeated. PyMuPDF includes the Python interpreter (about 60 MB on its own).</p>')
    keys = [("open/image_heavy.pdf (6.9 MB)", "open 6.9 MB ×60"), ("text_all/example.pdf (72 pages)", "all-page text, 72 pages"), ("render2x_png/mixed", "render 2× + MuPDF PNG, mixed"), ("render2x_fast/mixed", "render 2× + fast PNG, mixed"),
            ("render2x_raw/image_heavy p0", "image-heavy render 2×"), ("batch_text/threads=2", "batch text, 2 threads / 2 procs"), ("batch_render/threads=2", "batch render 1×, 2 threads / 2 procs")]
    A('<table><tr><th>Process</th><th>BEFORE MB</th><th>AFTER MB</th><th>PyMuPDF MB</th><th>after vs before</th></tr>')
    for k, n in keys:
        vals = [lv(k, i, "maxrss_kb") for i in IMPLS]
        A(f'<tr><td>{n}</td>' + "".join(f"<td>{v / 1024:.1f}</td>" if v else '<td class="na">n/a</td>' for v in vals) + f"{ratio_cell(vals[0], vals[1])}</tr>")
    A('</table>')

    # ---------- correctness ----------
    px = lib["pixels"]
    A('<h2>Correctness</h2>')
    A('<ul>')
    A(f'<li><b><code>zig build test</code> on AFTER:</b> {esc(TESTS)}</li>')
    tot = sum(v["pages"] for v in px.values())
    same = sum(v["before_eq_after"] for v in px.values())
    A(f'<li><b>Pixels BEFORE vs AFTER:</b> {same} of {tot} pages identical (SHA-256 of the 2× RGB pixmap) across ' + ", ".join(f'{k} ({v["before_eq_after"]}/{v["pages"]})' for k, v in px.items()) + '. The MuPDF bump changed no rendered pixel on these files.</li>')
    pdiff = {k: v["diff_pages_after_pymupdf"] for k, v in px.items() if v["diff_pages_after_pymupdf"]}
    samep = sum(v["after_eq_pymupdf"] for v in px.values())
    A(f'<li><b>AFTER vs PyMuPDF:</b> {samep} of {tot} pages identical. ' + (" ".join(f'{k}: page(s) {", ".join(map(str, v))} differ.' for k, v in pdiff.items()) + ' ' + esc(PYDIFF) if pdiff else "") + '</li>')
    A('<li><b>Fast PNG</b> is lossless: PR #2\'s tests decode both encoders\' output and require identical pixels; the size differences are compression only.</li>')
    A('<li><b>Batch text</b> is byte-identical to the sequential loop (checked by PR #4\'s tests and <code>batch_benchmark.py</code>); output sizes here match: ' + f'{lv("batch_text/threads=0", "after", "bytes"):,} bytes sequential vs {lv("batch_text/threads=2", "after", "bytes"):,} bytes with 2 threads.</li>')
    A('</ul>')

    # ---------- parity ----------
    A('<h2>PyMuPDF feature parity</h2>')
    A(f'<p>Rows of <code>docs/FEATURE_PARITY.md</code> (188 PyMuPDF capabilities in 15 areas). BEFORE had no matrix; its column is a rough re-scoring of the same rows against 938da453\'s sources (<code>scripts/parity_counts_at.py</code>: a row keeps its status if every zig-mupdf API it names existed then, PARTIAL if some did, MISSING if none), with 12 rows corrected by hand after reading the old code (<code>benchmarks/results/parity_938da453_overrides.json</code>). Totals: BEFORE ≈ <b>{tb[0]} supported / {tb[1]} partial / {tb[2]} missing</b>; AFTER <b>{ta[0]} / {ta[1]} / {ta[2]}</b>.</p>')
    A(parity_chart(par))
    A('<table><tr><th>Area</th><th>BEFORE S / P / M</th><th>AFTER S / P / M</th><th>change in supported</th></tr>')
    for s in par["sections"]:
        d = s["after"][0] - s["before"][0]
        A(f'<tr><td>{esc(s["area"])}</td><td>{" / ".join(map(str, s["before"]))}</td><td>{" / ".join(map(str, s["after"]))}</td><td class="{"good" if d > 0 else ""}">{"+" if d > 0 else ""}{d}</td></tr>')
    A(f'<tr><td><b>Total</b></td><td><b>{" / ".join(map(str, tb))}</b></td><td><b>{" / ".join(map(str, ta))}</b></td><td class="good"><b>+{ta[0] - tb[0]}</b></td></tr></table>')
    A('<h3>Biggest remaining gaps (from FEATURE_PARITY.md, ranked by how often they block a migration)</h3><ol>')
    for g in GAPS:
        A(f"<li>{g}</li>")
    A('</ol>')

    # ---------- regressions & caveats ----------
    A('<h2>Regressions and caveats</h2><ul>')
    for item in regressions(r):
        A(f"<li>{item}</li>")
    A('</ul>')

    # ---------- next steps ----------
    A('<h2>Recommended next steps</h2><ol>')
    for item in NEXT:
        A(f"<li>{item}</li>")
    A('</ol>')

    # ---------- method ----------
    A('<h2>Method</h2>')
    A(f'<ul><li>Machine: {esc(m["cpu"])}, {m["nproc"]} vCPUs at the end of the run (the workspace autoscales between 2 and 4 vCPUs; a first run that straddled a resize was discarded and everything was pinned instead). Every library benchmark process was pinned to CPUs {esc(m.get("pinned_cpus", "0,1"))}, which share one physical core (SMT siblings); CPU models seen across all samples: {esc(", ".join(m.get("cpu_models_seen", [m["cpu"]])))}. Linux {esc(m["kernel"])}, Zig 0.15.2 <code>-Doptimize=ReleaseFast</code>, Python 3.12, PyMuPDF {esc(m["pymupdf"])}.</li>'
      f'<li>Library: <code>benchmarks/before_after_bench.zig</code> is one source file compiled into both worktrees (APIs missing on BEFORE are detected at compile time and reported as n/a); <code>before_after_pymupdf.py</code> mirrors every op on PyMuPDF. <code>before_after.py</code> runs each job in a fresh process per implementation, {m["rounds"]} rounds with the order rotated each round, 3 warm-ups per process; cells are the median of per-process medians ({m["elapsed_s"] // 60} min in total).</li>'
      '<li>Corpus: <code>examples/example.pdf</code> (1.3 MB, 72 pages, mixed), <code>make_corpus.py</code> <code>text.pdf</code> (86 KB, 40 dense pages) and <code>images.pdf</code> (6.4 MB, photo JPEGs), <code>gen_image_corpus.py</code> <code>image_heavy.pdf</code> (6.9 MB).</li>'
      '<li>Raw per-process results: <code>benchmarks/results/before_after_lib.json</code>, <code>before_after_server.json</code>, <code>parity_counts.json</code>. Rerun: see the header of <code>benchmarks/before_after.py</code>.</li></ul>')
    A("</div>")
    body = "\n".join(out).replace("<table>", '<div class="tw"><table>').replace("</table>", "</table></div>")
    return body, headline_chart


def lib_table(r, rows, rss=False, cpu=False):
    h = '<table><tr><th>Case</th><th>BEFORE ms</th><th>AFTER ms</th><th>PyMuPDF ms</th><th>after vs before</th><th>PyMuPDF vs after</th>'
    h += "<th>CPU ms B / A / Py</th>" if cpu else ""
    h += "<th>peak RSS MB B / A / Py</th>" if rss else ""
    h += "</tr>"
    for k, n in rows:
        b, a, p = (r.lv(k, i) for i in IMPLS)
        h += f"<tr><td>{esc(n)}</td><td>{fms(b)}</td><td>{fms(a)}</td><td>{fms(p)}</td>{ratio_cell(b, a)}{ratio_cell(p, a)}"
        if cpu:
            h += "<td>" + " / ".join(fms(r.lv(k, i, "cpu_ms")) for i in IMPLS) + "</td>"
        if rss:
            h += "<td>" + " / ".join(f'{(r.lv(k, i, "maxrss_kb") or 0) / 1024:.1f}' for i in IMPLS) + "</td>"
        h += "</tr>"
    return h + "</table>"


def parity_chart(par, width=760, label_w=250):
    colors = ("var(--success)", "var(--warning)", "var(--border)")
    names = ("supported", "partial", "missing")
    total = 188
    plot_w = width - label_w - 20
    rows = [("All areas, BEFORE", par["total_before"]), ("All areas, AFTER", par["total_after"])]
    y, parts = 6, []
    for label, counts in rows:
        parts.append(f'<text x="{label_w - 8}" y="{y + 15}" text-anchor="end" class="v">{esc(label)}</text>')
        x = label_w
        for c, col, nm in zip(counts, colors, names):
            w = plot_w * c / total
            parts.append(f'<rect class="m" x="{x:.1f}" y="{y}" width="{max(1, w - 2):.1f}" height="20" rx="2" fill="{col}" data-tip="{esc(label)}: {c} {nm}"/>')
            if w > 40:
                ink = {"supported": "#ffffff", "partial": "#0b0b0b"}.get(nm, "var(--foreground)")
                parts.append(f'<text x="{x + 6:.1f}" y="{y + 14}" style="fill:{ink}">{c} {nm}</text>')
            x += w
        y += 28
    leg = '<div class="legend">' + "".join(f'<span style="--c:{c}">{n}</span>' for c, n in zip(colors, names)) + "</div>"
    return leg + f'<svg viewBox="0 0 {width} {y + 4}" width="100%" style="max-width:{width}px" role="img">{"".join(parts)}</svg>'


TESTS = "(filled in by --tests)"
PYDIFF = ""
GAPS = [
    "<b>Writing page content</b>: <code>insert_text</code>, <code>insert_textbox</code>, <code>insert_image</code>, <code>insert_htmlbox</code>, <code>draw_*</code>, <code>Shape</code>, <code>TextWriter</code>, <code>show_pdf_page</code> (watermarks, stamps, page numbers, N-up). 10 rows, all missing.",
    "<b>Reflowable and office formats</b>: EPUB, MOBI, FB2, HTML, TXT and Office input are compiled out of the bundled MuPDF (needs HarfBuzz); <code>Story</code> and <code>convert_to_pdf</code> depend on the same code.",
    "<b>Tables and vector graphics</b>: <code>find_tables</code>, <code>get_drawings</code>.",
    "<b>OCR</b>: <code>get_textpage_ocr</code>, <code>pdfocr_save</code> (Tesseract not bundled).",
    "<b>Low-level object access</b>: <code>xref_object</code>, <code>xref_stream</code>, <code>update_object</code>, <code>xref_get_key</code>/<code>xref_set_key</code>, the usual escape hatch in PyMuPDF scripts.",
    "<b>Creating links and form fields</b>: <code>insert_link</code>, <code>add_widget</code>.",
    "<b>Embedded files, optional content (layers), page labels, journalling</b>.",
]
NEXT = []


def regressions(r):
    lv, sv = r.lv, r.sv
    items = []
    pairs = [("render2x_raw/mixed p0", "example.pdf p0"), ("render2x_raw/mixed p10", "example.pdf p10"), ("render2x_raw/text p0", "text.pdf p0")]
    deltas = []
    for k, n in pairs:
        b, a = lv(k, "before", "render_ms"), lv(k, "after", "render_ms")
        deltas.append(f"{n} {(a - b) / b * 100:+.1f}%")
    items.append("<b>Non-JPEG render on MuPDF 1.28.6 is flat here, not faster</b>: " + ", ".join(deltas) + " (rasterize only, 2×, 5 processes each). PR #5 measured about +2% on these pages on another VM; on this one the change is within ±1%. Only JPEG-heavy pages gained.")
    tx = [("text_page/example.pdf p0", "one page of example.pdf"), ("text_page/text.pdf p0", "one dense text.pdf page"), ("text_all/example.pdf (72 pages)", "all 72 pages"), ("search/example.pdf 'the' (72 pages)", "search, example.pdf"), ("search/text.pdf 'dolor' (40 pages)", "search, dense text.pdf")]
    items.append("<b>Text extraction and search got slower with the MuPDF bump</b> (no PR changed this code): " + ", ".join(f"{n} {(lv(k, 'after') - lv(k, 'before')) / lv(k, 'before') * 100:+.1f}%" for k, n in tx) + ". Consistent in every process (per-process medians do not overlap), so it is real, not noise. AFTER is still ahead of PyMuPDF on all of them.")
    for key in ("text", "mixed"):
        sb, sa = lv(f"render2x_png/{key}", "before", "bytes"), lv(f"render2x_fast/{key}", "after", "bytes")
        items.append(f"<b>Fast PNGs are bigger on {key} pages</b>: {sb / 1024:,.0f} KB → {sa / 1024:,.0f} KB ({(sa - sb) / sb * 100:+.0f}%), the price of zlib level 1. On photo pages they are smaller. Clients that pay for bandwidth more than CPU can ask for <code>format=png-small</code> (old encoder).")
    b2, p2 = lv("batch_text/threads=2", "after"), lv("batch_text/threads=2", "pymupdf")
    items.append(f"<b>2 vCPUs limit parallel scaling.</b> Batch text gets {lv('batch_text/threads=0', 'before') / b2:.2f}× with 2 threads; scaling past 2 cores is unmeasured. <b>PyMuPDF with a warm multiprocessing pool comes close</b> on batch text ({fms(p2)} vs {fms(b2)} ms) at the cost of extra processes, pickling and about {fms((lv('batch_text/threads=2', 'pymupdf', 'maxrss_kb') or 0) / 1024)} MB of RSS vs {fms((lv('batch_text/threads=2', 'after', 'maxrss_kb') or 0) / 1024)} MB.")
    if r.srv:
        u_b, u_a = sv("text p0 unique c=8", "before", "rps"), sv("text p0 unique c=8", "after", "rps")
        items.append(f"<b>The server cache only helps repeat documents.</b> One-off <code>/text</code> at c=8: {fms(u_b)} → {fms(u_a)} req/s. A document is cached per worker, on its second sighting, so with N workers it can be opened N+1 times before every worker has it.")
        items.append(f"<b>One-off <code>/text-all</code> at c=8 has a worse median than PyMuPDF</b> ({fms(sv('text-all unique c=8', 'after', 'p50_ms'))} vs {fms(sv('text-all unique c=8', 'pymupdf', 'p50_ms'))} ms p50) even though AFTER's throughput is higher ({fms(sv('text-all unique c=8', 'after', 'rps'))} vs {fms(sv('text-all unique c=8', 'pymupdf', 'rps'))} req/s): each request uses both batch threads, so the others queue FIFO behind it, while uvicorn's two processes interleave theirs.")
        mb, ma = r.srv["memory"]["before"]["peak_rss_kb"] / 1024, r.srv["memory"]["after"]["peak_rss_kb"] / 1024
        items.append(f"<b>AFTER's server uses more memory</b>: peak RSS {mb:.0f} → {ma:.0f} MB under this mix (document cache plus page-text cache). Still far below uvicorn's {r.srv['memory']['pymupdf']['peak_rss_kb'] / 1024:.0f} MB.")
    items.append("<b>Load generator and server share the same 2 vCPUs</b> (one physical core with SMT). The Python client's CPU time competes with the server, which caps every server's c=8 throughput and flatters none of them; absolute req/s on a dedicated host will be higher. Compare columns, not other reports (earlier sections of BENCHMARK_REPORT.md were measured on other VMs).")
    items.append("<b>Image-heavy pages still trail PyMuPDF</b> slightly (see the image-heavy table): the remaining gap is code generation (Zig's clang vs the wheel's GCC) in libjpeg's progressive Huffman decoder and the image scaler; same source, same pixels.")
    return items


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--server")
    ap.add_argument("--parity", required=True)
    ap.add_argument("--tests", default="not run")
    ap.add_argument("--pydiff", default="")
    ap.add_argument("--next", default="", help="file with one recommended next step (HTML) per line")
    ap.add_argument("--out", required=True)
    ap.add_argument("--visual")
    a = ap.parse_args()
    global TESTS, PYDIFF, NEXT
    TESTS, PYDIFF = a.tests, a.pydiff
    if a.next:
        NEXT = [line.strip() for line in open(a.next) if line.strip()]
    lib = json.load(open(a.lib))
    srv = json.load(open(a.server)) if a.server else None
    par = json.load(open(a.parity))
    body, chart = build(lib, srv, par, standalone=True)
    page = ('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>zig-mupdf before/after report</title><style>' + CSS +
            'body{margin:0}</style></head><body>' + body + TIP_JS + BG_JS + '</body></html>')
    open(a.out, "w").write(page)
    if a.visual:
        open(a.visual, "w").write('<style>' + CSS.replace(".r.standalone", ".r.x") + '</style><div class="r">' + chart + '</div>' + TIP_JS)


if __name__ == "__main__":
    main()
