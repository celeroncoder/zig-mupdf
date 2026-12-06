#!/usr/bin/env python3
"""Rough feature-parity count for an older checkout, using today's matrix.

docs/FEATURE_PARITY.md was introduced after 938da453, so earlier commits have
no tracked count. This script re-scores every SUPPORTED / PARTIAL row of the
current matrix against another checkout's sources:

  - every zig-mupdf API name in the row exists there  -> keep the row's status
  - only some of them exist                           -> PARTIAL
  - none of them exist                                -> MISSING

API names are the identifiers in the zig-mupdf column (`doc.insertPdf`,
`SaveOptions.encryption`, `.redact`, ...), looked up as whole words in that
checkout's src/*.zig. Rows without a name ("same", "loop over ...") keep their
status. It is a heuristic: a name that existed with fewer options scores as
supported. --verbose prints every downgraded row for a manual check.

    python3 scripts/parity_counts_at.py /path/to/old/checkout [--verbose] [--json out.json]
        [--overrides corrections.json]

--overrides maps the start of a row's PyMuPDF cell to the status that a manual
check of the old sources gave (benchmarks/results/parity_938da453_overrides.json).
"""
import glob
import json
import os
import re
import sys

STATUSES = ("SUPPORTED", "PARTIAL", "MISSING")
IGNORE = {"allocator", "path", "data", "magic", "ctx", "doc", "page", "n", "pw", "key", "value", "at", "width",
          "height", "start", "end", "order", "entries", "index", "xref", "deinit", "same", "loop", "over", "then",
          "pageCount", "c", "mupdf", "std", "true", "false", "null", "garbage"}


def names(cell):
    out = set()
    for code in re.findall(r"`([^`]+)`", cell):
        code = re.sub(r"\([^)]*\)", "()", code)
        for ident in re.findall(r"[A-Za-z_][A-Za-z0-9_]*", code):
            if ident not in IGNORE and len(ident) > 2:
                out.add(ident)
    return out


def main():
    root = sys.argv[1]
    verbose = "--verbose" in sys.argv
    src = ""
    for f in glob.glob(os.path.join(root, "src", "*.zig")):
        if f.endswith("_test.zig"):
            continue
        src += open(f).read()
    words = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", src))

    overrides = {}
    if "--overrides" in sys.argv:
        overrides = {k: v for k, v in json.load(open(sys.argv[sys.argv.index("--overrides") + 1])).items() if not k.startswith("_")}
    text = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs", "FEATURE_PARITY.md")).read()
    detail = text.split("## Detailed matrix", 1)[1]
    sections, total_now, total_then = [], [0, 0, 0], [0, 0, 0]
    for section in re.split(r"^### ", detail, flags=re.M)[1:]:
        title, body = section.split("\n", 1)
        now, then = [0, 0, 0], [0, 0, 0]
        for row in re.findall(r"^\|(.*)\|\s*$", body, flags=re.M):
            cells = [c.strip() for c in row.split("|")]
            if len(cells) < 3 or cells[2] not in STATUSES:
                continue
            status = cells[2]
            now[STATUSES.index(status)] += 1
            old = status
            if status != "MISSING":
                ns = names(cells[1])
                if ns:
                    have = {n for n in ns if n in words}
                    if not have:
                        old = "MISSING"
                    elif have != ns:
                        old = "PARTIAL"
                    if old != status and verbose:
                        print(f"{title.strip()}: {cells[0]} :: {status} -> {old} (missing: {sorted(ns - have)})", file=sys.stderr)
            for prefix, forced in overrides.items():
                if cells[0].startswith(prefix):
                    old = forced
            then[STATUSES.index(old)] += 1
        sections.append({"area": title.strip(), "after": now, "before": then})
        total_now = [a + b for a, b in zip(total_now, now)]
        total_then = [a + b for a, b in zip(total_then, then)]
    result = {"sections": sections, "total_after": total_now, "total_before": total_then}
    print(f"{'Area':<45} {'before S/P/M':>14} {'after S/P/M':>14}")
    for s in sections:
        print(f"{s['area']:<45} {'/'.join(map(str, s['before'])):>14} {'/'.join(map(str, s['after'])):>14}")
    print(f"{'Total':<45} {'/'.join(map(str, total_then)):>14} {'/'.join(map(str, total_now)):>14}")
    if "--json" in sys.argv:
        with open(sys.argv[sys.argv.index("--json") + 1], "w") as f:
            json.dump(result, f, indent=1)


if __name__ == "__main__":
    main()
