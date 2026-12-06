#!/usr/bin/env python3
"""Compare zig-mupdf's Page.getImages / Document.extractImage with PyMuPDF's
`page.get_images(full=True)` / `doc.extract_image(xref)`.

Usage:
    python scripts/image_parity.py [--dump zig-out/bin/mupdf-image-parity-dump]
                                   [--report out.json] file_or_dir...

For every PDF: the image lists must be equal (order and duplicates included),
every extract_image field must be equal, and the image bytes must be
identical. When bytes differ, the pixels of both are decoded and compared;
that is reported separately (still a mismatch for passthrough formats).

Set IMAGE_PARITY_PASSWORD to open encrypted files on both sides.
Exit status is non-zero on any mismatch.
"""
import argparse
import collections
import hashlib
import json
import os
import subprocess
import sys
import tempfile

import pymupdf

pymupdf.TOOLS.mupdf_display_errors(False)
pymupdf.TOOLS.mupdf_display_warnings(False)

# Formats PyMuPDF returns as the stored stream (everything else is produced by
# MuPDF's encoders).
PASSTHROUGH = {"jpeg", "jpx", "bmp", "gif", "jxr", "png", "pnm", "tiff"}


def collect(paths):
    files = []
    for p in paths:
        if os.path.isdir(p):
            files += sorted(os.path.join(p, f) for f in os.listdir(p) if f.lower().endswith(".pdf"))
        else:
            files.append(p)
    return files


def name_from_hex(h):
    """Our raw PDF name bytes -> the str PyMuPDF would produce."""
    return pymupdf.JM_EscapeStrFromStr(bytes.fromhex(h).decode("utf-8", "surrogateescape"))


def err_kind(e):
    return "InvalidArgument" if isinstance(e, ValueError) else "MupdfError"


def pymupdf_side(path):
    rec = {"file": path}
    try:
        doc = pymupdf.open(path)
        doc.page_count  # noqa: B018 -- raises for unreadable page trees
    except Exception:
        rec["open_error"] = True
        return rec, {}
    if doc.needs_pass and os.environ.get("IMAGE_PARITY_PASSWORD"):
        doc.authenticate(os.environ["IMAGE_PARITY_PASSWORD"])
    if doc.is_encrypted:  # still locked
        rec["encrypted"] = True
        return rec, {}
    pages, xrefs = [], []
    for pno in range(doc.page_count):
        try:
            imgs = [list(t) for t in doc[pno].get_images(full=True)]
        except Exception as e:  # noqa: BLE001
            pages.append({"error": err_kind(e)})
            continue
        pages.append({"images": imgs})
        for t in imgs:
            if t[0] not in xrefs:
                xrefs.append(t[0])
    extract, blobs = [], {}
    for xref in xrefs:
        try:
            d = doc.extract_image(xref)
        except Exception as e:  # noqa: BLE001
            extract.append({"xref": xref, "error": err_kind(e)})
            continue
        blobs[xref] = d["image"]
        extract.append({
            "xref": xref, "ext": d["ext"], "width": d["width"], "height": d["height"],
            "colorspace": d["colorspace"], "bpc": d["bpc"], "xres": d["xres"], "yres": d["yres"],
            "smask": d["smask"], "size": d["size"], "cs-name": d["cs-name"],
            "sha256": hashlib.sha256(d["image"]).hexdigest(),
        })
    rec["pages"], rec["extract"] = pages, extract
    return rec, blobs


def ours_normalised(rec):
    for page in rec.get("pages", []):
        for t in page.get("images", []):
            for i in (5, 6, 7, 8):
                t[i] = name_from_hex(t[i])
    return rec


def pixels(data):
    pix = pymupdf.Pixmap(data)
    return (pix.width, pix.height, pix.n, pix.alpha, pix.colorspace.name if pix.colorspace else None, pix.samples)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", default="zig-out/bin/mupdf-image-parity-dump")
    ap.add_argument("--report")
    ap.add_argument("paths", nargs="+")
    args = ap.parse_args()

    files = collect(args.paths)
    out_dir = tempfile.mkdtemp(prefix="image-parity-")
    proc = subprocess.run([args.dump, out_dir, *files], capture_output=True, text=True, timeout=3600)
    if proc.returncode != 0:
        print(proc.stderr, file=sys.stderr)
        sys.exit(f"dump tool failed with {proc.returncode}")
    ours_all = [ours_normalised(json.loads(line)) for line in proc.stdout.splitlines()]
    assert len(ours_all) == len(files), (len(ours_all), len(files))

    stats = collections.Counter()
    by_ext = collections.defaultdict(collections.Counter)
    mismatches = []
    for idx, (path, ours) in enumerate(zip(files, ours_all)):
        theirs, blobs = pymupdf_side(path)
        stats["files"] += 1
        if "open_error" in theirs or "encrypted" in theirs:
            same = ("open_error" in ours) == ("open_error" in theirs) and \
                   ("encrypted" in ours) == ("encrypted" in theirs)
            stats["skipped (open error / encrypted)"] += 1
            if not same:
                mismatches.append((path, "open/encrypted state differs", ours, theirs))
            continue
        if "open_error" in ours or "encrypted" in ours:
            mismatches.append((path, "zig failed to open", ours, {}))
            continue

        stats["pages"] += len(theirs["pages"])
        if len(ours["pages"]) != len(theirs["pages"]):
            mismatches.append((path, "page count", len(ours["pages"]), len(theirs["pages"])))
            continue
        for pno, (a, b) in enumerate(zip(ours["pages"], theirs["pages"])):
            # Page load / listing failures: both sides must fail (error names differ).
            if ("error" in a) != ("error" in b) or ("error" not in b and a != b):
                mismatches.append((path, f"page {pno} get_images", a, b))
            stats["get_images entries"] += len(b.get("images", []))
            stats["max entries on one page"] = max(stats["max entries on one page"], len(b.get("images", [])))

        theirs_x = {e["xref"]: e for e in theirs["extract"]}
        for a in ours["extract"]:
            b = theirs_x.get(a["xref"])
            stats["extract_image calls"] += 1
            if b is None:
                mismatches.append((path, f"xref {a['xref']} only extracted by zig", a, None))
                continue
            if "error" in a or "error" in b:
                stats["extract errors (both sides)"] += ("error" in a and "error" in b)
                if a.get("error") != b.get("error"):
                    mismatches.append((path, f"xref {a['xref']} error", a, b))
                continue
            fields = [k for k in b if k not in ("sha256",) and a.get(k) != b[k]]
            if fields:
                mismatches.append((path, f"xref {a['xref']} fields {fields}", a, b))
            ext = b["ext"]
            kind = "passthrough" if ext in PASSTHROUGH and not (ext == "jpeg" and b["colorspace"] == 4) else "re-encoded"
            if ext == "png" and kind == "passthrough":
                # PNG is a passthrough type only for stored PNG streams, which
                # PDFs do not have; PyMuPDF's PNGs come from its encoder.
                kind = "re-encoded"
            label = f"{ext} ({kind})"
            by_ext[label]["count"] += 1
            if a["sha256"] == b["sha256"]:
                by_ext[label]["bytes identical"] += 1
                continue
            data = open(os.path.join(out_dir, a["path"]), "rb").read()
            try:
                same_px = pixels(data) == pixels(blobs[a["xref"]])
            except Exception:  # noqa: BLE001
                same_px = False
            by_ext[label]["pixels identical, bytes differ" if same_px else "DIFFERENT"] += 1
            if kind == "passthrough" or not same_px:
                mismatches.append((path, f"xref {a['xref']} {label} bytes differ (pixels same: {same_px})", None, None))

    print(f"PyMuPDF {pymupdf.VersionBind} (MuPDF {pymupdf.VersionFitz})")
    for k, v in stats.items():
        print(f"  {k}: {v}")
    print("  extract_image results by ext:")
    for label in sorted(by_ext):
        c = by_ext[label]
        print(f"    {label}: " + ", ".join(f"{k}={v}" for k, v in sorted(c.items())))
    print(f"  mismatches: {len(mismatches)}")
    for m in mismatches[:50]:
        print("   ", m[0], m[1])
        if m[2] is not None or m[3] is not None:
            print("      zig    :", str(m[2])[:400])
            print("      pymupdf:", str(m[3])[:400])
    if args.report:
        with open(args.report, "w") as f:
            json.dump({"stats": stats, "by_ext": by_ext,
                       "mismatches": [list(map(str, m)) for m in mismatches]}, f, indent=1)
    sys.exit(1 if mismatches else 0)


if __name__ == "__main__":
    main()
