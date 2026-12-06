#!/usr/bin/env python3
"""Compare Page.getImageInfo / Page.countImages with PyMuPDF get_image_info().

Builds a corpus of tricky PDFs, then for every page of every file checks:
  * countImages() == len(getImageInfo()) == len(page.get_image_info())
  * each entry: number, bbox and transform (within --tol), width, height,
    colorspace, cs-name, xres, yres, bpc, size, has-mask
  * with xrefs=True: the xref of each entry (and size, which changes)

Then times countImages / getImageInfo against len(page.get_image_info()).

Needs pymupdf (and numpy for the large-image corpus file) and a built
`zig build image-info` (pass -Doptimize=ReleaseFast for timings).

Usage:
  python3 scripts/compare_image_info.py [--zig zig] [--tol 0.01] [--time 5] [--keep DIR]
"""
import argparse
import glob
import json
import math
import os
import random
import subprocess
import sys
import tempfile
import time
import zlib

import pymupdf

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)


# ---------------------------------------------------------------------------
# Corpus
# ---------------------------------------------------------------------------

def png_bytes(w, h, alpha, seed):
    rng = random.Random(seed)
    n = 4 if alpha else 3
    pix = pymupdf.Pixmap(pymupdf.csRGB, w, h, bytes(rng.getrandbits(8) for _ in range(w * h * n)), alpha)
    return pix.tobytes("png")


def jpeg_bytes(w, h, seed):
    rng = random.Random(seed)
    pix = pymupdf.Pixmap(pymupdf.csRGB, w, h, bytes(rng.getrandbits(8) for _ in range(w * h * 3)), 0)
    return pix.tobytes("jpeg")


def make_pymupdf_mix(path):
    """PDFs as PyMuPDF writes them: insert_image, show_pdf_page, rotation."""
    doc = pymupdf.open()
    png_a = png_bytes(32, 24, True, 1)
    jpg = jpeg_bytes(40, 30, 2)

    # 0: SMask PNG, JPEG, the same JPEG xref again
    p = doc.new_page()
    p.insert_text((50, 50), "pymupdf mix")
    p.insert_image(pymupdf.Rect(50, 100, 250, 250), stream=png_a)
    x = p.insert_image(pymupdf.Rect(300, 100, 500, 250), stream=jpg)
    p.insert_image(pymupdf.Rect(300, 300, 400, 400), xref=x)

    # 1-3: rotated pages, one image inserted rotated
    for rot in (90, 180, 270):
        p = doc.new_page(width=500, height=700)
        p.insert_image(pymupdf.Rect(20, 30, 220, 180), stream=jpg)
        p.insert_image(pymupdf.Rect(250, 400, 450, 650), stream=png_a, rotate=90)
        p.insert_image(pymupdf.Rect(100, 300, 160, 340), xref=x)
        if rot == 270:
            p.set_cropbox(pymupdf.Rect(10, 15, 480, 690))
        p.set_rotation(rot)

    # 4: page 0 shown twice as form XObjects
    src = pymupdf.open("pdf", doc.tobytes())
    p = doc.new_page()
    p.show_pdf_page(pymupdf.Rect(0, 0, 300, 400), src, 0)
    p.show_pdf_page(pymupdf.Rect(300, 400, 600, 800), src, 0, rotate=90)

    # 5: text only, 6: vectors only
    doc.new_page().insert_text((72, 72), "only text on this page")
    p = doc.new_page()
    p.draw_rect(pymupdf.Rect(50, 50, 300, 300), color=(1, 0, 0), fill=(0, 0, 1))
    p.draw_circle((300, 400), 80)

    # 7: 300 distinct tiny images (more than getImages' 256 cap) + one drawn 40 times
    p = doc.new_page()
    for i in range(300):
        r = pymupdf.Rect(0, 0, 10, 10) + (20 + (i % 25) * 22, 20 + (i // 25) * 22) * 2
        p.insert_image(r, stream=png_bytes(4, 4, False, 1000 + i))
    for i in range(40):
        p.insert_image(pymupdf.Rect(30 + i * 12, 700, 40 + i * 12, 710), xref=x)

    # 8: partly and fully off-page images
    p = doc.new_page()
    p.insert_image(pymupdf.Rect(-100, -50, 100, 100), stream=jpg)
    p.insert_image(pymupdf.Rect(700, 900, 900, 1000), xref=x)

    # 9: random placements
    rng = random.Random(9)
    p = doc.new_page()
    for i in range(25):
        x0, y0 = rng.uniform(0, 500), rng.uniform(0, 700)
        r = pymupdf.Rect(x0, y0, x0 + rng.uniform(5, 150), y0 + rng.uniform(5, 150))
        p.insert_image(r, xref=x, rotate=rng.choice((0, 90, 180, 270)), keep_proportion=rng.random() < 0.5)

    doc.save(path, garbage=0)


def make_text_and_images(path):
    """A typical report: 30 pages of dense text, a few images on some pages."""
    doc = pymupdf.open()
    jpg = jpeg_bytes(120, 90, 3)
    words = ("lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor "
             "incididunt ut labore et dolore magna aliqua").split()
    rng = random.Random(30)
    x = 0
    for i in range(30):
        p = doc.new_page()
        text = " ".join(rng.choice(words) for _ in range(700))
        p.insert_textbox(pymupdf.Rect(50, 50, 545, 790), text, fontsize=9)
        if i % 3 == 0:
            if x:
                p.insert_image(pymupdf.Rect(60, 600, 260, 750), xref=x)
            else:
                x = p.insert_image(pymupdf.Rect(60, 600, 260, 750), stream=jpg)
            p.insert_image(pymupdf.Rect(300, 600, 500, 750), stream=png_bytes(64, 48, i % 2 == 0, 500 + i))
    doc.save(path)


def make_raw_tricky(path):
    """Content-stream cases PyMuPDF's writer does not produce."""
    from make_image_info_fixture import Pdf

    pdf = Pdf()
    catalog = pdf.reserve()
    pages = pdf.reserve()
    font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
    pix = bytes(((x * 37) % 256, (y * 53) % 256, (x * y) % 256)[k] for y in range(8) for x in range(8) for k in range(3))
    im = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceRGB "
                    "/BitsPerComponent 8 /Filter /FlateDecode", zlib.compress(pix))
    kids = []

    def page(content, resources="", extra="", box="[0 0 400 400]"):
        contents = pdf.stream("", content)
        kids.append(pdf.add("<< /Type /Page /Parent %d 0 R /MediaBox %s /Contents %d 0 R "
                            "/Resources << /Font << /F1 %d 0 R >> %s >> %s >>"
                            % (pages, box, contents, font, resources, extra)))

    # 0: tiling pattern whose cell draws the image, filling a rect (many tiles)
    pat = pdf.stream("/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 50 50] "
                     "/XStep 50 /YStep 50 /Resources << /XObject << /Im %d 0 R >> >>" % im,
                     "q 40 0 0 40 5 5 cm /Im Do Q")
    page("/Pattern cs /P1 scn 20 20 200 120 re f", "/Pattern << /P1 %d 0 R >>" % pat)

    # 1: Type3 font whose glyph draws an image (d0, coloured)
    glyph = pdf.stream("", "1000 0 d0 q 800 0 0 800 100 0 cm /Im Do Q")
    t3 = pdf.add("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] "
                 "/CharProcs << /g %d 0 R >> /Encoding << /Type /Encoding /Differences [65 /g] >> "
                 "/FirstChar 65 /LastChar 65 /Widths [1000] /Resources << /XObject << /Im %d 0 R >> >> >>" % (glyph, im))
    page("BT /T3 30 Tf 50 300 Td (AAA) Tj ET", "/Font << /F1 %d 0 R /T3 %d 0 R >>" % (font, t3))

    # 2: luminosity soft mask whose group draws the image, then a masked image draw
    mgroup = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 400 400] /Group << /S /Transparency /CS /DeviceGray >> "
                        "/Resources << /XObject << /Im %d 0 R >> >>" % im, "q 200 0 0 200 50 50 cm /Im Do Q")
    gs_mask = pdf.add("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /G %d 0 R >> >>" % mgroup)
    page("q /GM gs 100 0 0 100 100 100 cm /Im Do Q", "/XObject << /Im %d 0 R >> /ExtGState << /GM %d 0 R >>" % (im, gs_mask))

    # 3: hidden optional content around one image, visible around another
    ocg = pdf.add("<< /Type /OCG /Name (hidden) >>")
    page("/OC /oc1 BDC q 50 0 0 50 50 50 cm /Im Do Q EMC q 50 0 0 50 200 200 cm /Im Do Q",
         "/XObject << /Im %d 0 R >> /Properties << /oc1 %d 0 R >>" % (im, ocg))

    # 4: shading pattern fill, `sh` at alpha 0.3 (skipped), image at alpha exactly 0.5 (kept)
    sh = pdf.add("<< /ShadingType 3 /ColorSpace /DeviceRGB /Coords [100 100 0 100 100 80] "
                 "/Function << /FunctionType 2 /Domain [0 1] /C0 [1 1 0] /C1 [0 0 1] /N 1 >> >>")
    shpat = pdf.add("<< /Type /Pattern /PatternType 2 /Shading %d 0 R >>" % sh)
    gs3 = pdf.add("<< /Type /ExtGState /ca 0.3 >>")
    gs5 = pdf.add("<< /Type /ExtGState /ca 0.5 >>")
    page("/Pattern cs /SP scn 20 20 150 150 re f q /G3 gs /Sh sh Q q /G5 gs 60 0 0 60 250 250 cm /Im Do Q",
         "/Pattern << /SP %d 0 R >> /Shading << /Sh %d 0 R >> /ExtGState << /G3 %d 0 R /G5 %d 0 R >> "
         "/XObject << /Im %d 0 R >>" % (shpat, sh, gs3, gs5, im))

    # 5: colorspaces / bit depths: Indexed, Separation, CMYK, ICCBased-less Lab, 16-bit, 1-bit gray, /Decode
    idx = pdf.stream("/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 8 "
                     "/ColorSpace [/Indexed /DeviceRGB 3 <FF000000FF000000FFFFFF00>]", bytes(i % 4 for i in range(16)))
    sep = pdf.stream("/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 8 "
                     "/ColorSpace [/Separation /Spot /DeviceCMYK << /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 1 0 0] /N 1 >>]",
                     bytes(range(0, 256, 16)))
    cmyk = pdf.stream("/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 8 /ColorSpace /DeviceCMYK "
                      "/Filter /FlateDecode", zlib.compress(bytes((i * 7) % 256 for i in range(64))))
    lab = pdf.stream("/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 8 "
                     "/ColorSpace [/Lab << /WhitePoint [0.95 1 1.09] /Range [-100 100 -100 100] >>]",
                     bytes((i * 5) % 256 for i in range(48)))
    b16 = pdf.stream("/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 16 /ColorSpace /DeviceGray",
                     bytes((i * 3) % 256 for i in range(32)))
    b1 = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 2 /BitsPerComponent 1 /ColorSpace /DeviceGray "
                    "/Decode [1 0] /Interpolate true", bytes([0xA5, 0x5A]))
    page(" ".join("q 40 0 0 40 %d 100 cm /%s Do Q" % (20 + i * 60, n) for i, n in enumerate(("I1", "I2", "I3", "I4", "I5", "I6"))),
         "/XObject << /I1 %d 0 R /I2 %d 0 R /I3 %d 0 R /I4 %d 0 R /I5 %d 0 R /I6 %d 0 R >>" % (idx, sep, cmyk, lab, b16, b1))

    # 6: UserUnit 2 + /Rotate 90 + skewed/rotated image matrices + ActualText around an image
    page("q 40 20 -20 40 100 100 cm /Im Do Q q 0 50 -50 0 300 100 cm /Im Do Q "
         "/Span << /ActualText (pic) >> BDC q 30 0 0 30 200 300 cm /Im Do Q EMC",
         "/XObject << /Im %d 0 R >>" % im, "/Rotate 90 /UserUnit 2", box="[0 0 400 300]")

    # 7: inline image mask (stencil) + inline DCT-less gray image, /Rotate 180, odd MediaBox origin
    page("q 1 0 0 rg 50 0 0 50 120 120 cm BI /W 8 /H 2 /IM true ID\n" + "\xa5\x5a" + "\nEI Q "
         "q 50 0 0 50 200 200 cm BI /W 2 /H 2 /CS /G /BPC 8 ID\n" + "\x10\x80\xc0\xff" + "\nEI Q",
         "", "/Rotate 180", box="[-50 -80 350 320]")

    # 8: same image XObject under two different names + a form reused under two names
    form = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /XObject << /Im %d 0 R >> >>" % im, "/Im Do")
    page("q 30 0 0 30 20 20 cm /A Do Q q 30 0 0 30 80 20 cm /B Do Q q 30 0 0 30 140 20 cm /F1x Do Q "
         "q 30 0 0 30 200 20 cm /F2x Do Q",
         "/XObject << /A %d 0 R /B %d 0 R /F1x %d 0 R /F2x %d 0 R >>" % (im, im, form, form))

    pdf.set(pages, "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join("%d 0 R" % k for k in kids), len(kids)))
    pdf.set(catalog, "<< /Type /Catalog /Pages %d 0 R /OCProperties << /OCGs [%d 0 R] /D << /OFF [%d 0 R] >> >> >>"
            % (pages, ocg, ocg))
    pdf.write(path, catalog)


def build_corpus(out):
    files = []
    p = os.path.join(out, "pymupdf_mix.pdf")
    make_pymupdf_mix(p)
    files.append(p)
    p = os.path.join(out, "text_and_images.pdf")
    make_text_and_images(p)
    files.append(p)
    p = os.path.join(out, "raw_tricky.pdf")
    make_raw_tricky(p)
    files.append(p)
    try:
        import numpy  # noqa: F401
        p = os.path.join(out, "image_heavy.pdf")
        subprocess.run([sys.executable, os.path.join(ROOT, "benchmarks", "gen_image_corpus.py"), p],
                       check=True, stdout=subprocess.DEVNULL)
        files.append(p)
    except ImportError:
        print("numpy not installed: skipping benchmarks/gen_image_corpus.py", file=sys.stderr)
    return files


# ---------------------------------------------------------------------------
# Comparison
# ---------------------------------------------------------------------------

def pymupdf_info(path, xrefs):
    doc = pymupdf.open(path)
    if doc.needs_pass:
        return None
    out = []
    for i in range(doc.page_count):
        try:
            out.append(doc.load_page(i).get_image_info(xrefs=xrefs))
        except Exception as e:  # noqa: BLE001
            out.append(e)
    return out


def zig_info(zig, path, xrefs):
    args = [zig, "dump", path] + (["xrefs"] if xrefs else [])
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode != 0:
        return None, r.stderr.strip().splitlines()[-1:] if r.stderr else ["exit %d" % r.returncode]
    return [json.loads(line) for line in r.stdout.splitlines() if line.strip()], None


def close(a, b, tol):
    return all(math.isclose(x, y, abs_tol=tol, rel_tol=1e-5) for x, y in zip(a, b))


def compare_file(zig, path, tol, stats):
    problems = []
    for xrefs in (False, True):
        try:
            ref = pymupdf_info(path, xrefs)
        except Exception as e:  # noqa: BLE001  (whole document rejected)
            got, err = zig_info(zig, path, xrefs)
            if got is None:
                return ["skipped (both reject the document: %s)" % str(e).splitlines()[0][:50]]
            return ["PyMuPDF rejects the document (%s) but zig does not" % e]
        if ref is None:
            return ["skipped (needs password)"]
        got, err = zig_info(zig, path, xrefs)
        if got is None:
            return ["zig failed: %s" % err]
        if len(got) != len(ref):
            problems.append("page count %d != %d" % (len(got), len(ref)))
            continue
        for pz, pr in zip(got, ref):
            pno = pz["page"]
            if isinstance(pr, Exception) or "error" in pz:
                stats["error_pages"] += 1
                if not (isinstance(pr, Exception) and "error" in pz):
                    problems.append("page %d: PyMuPDF %s, zig %s" % (pno, pr if isinstance(pr, Exception) else "ok",
                                                                    pz.get("error", "ok")))
                continue
            if not xrefs:
                stats["pages"] += 1
                stats["images"] += len(pr)
            if pz["count"] != len(pr) or len(pz["images"]) != len(pr):
                problems.append("page %d: countImages %d, getImageInfo %d, PyMuPDF %d"
                                % (pno, pz["count"], len(pz["images"]), len(pr)))
                continue
            for z, r in zip(pz["images"], pr):
                diffs = []
                if not close(z["bbox"], tuple(r["bbox"]), tol):
                    diffs.append("bbox %s vs %s" % (z["bbox"], tuple(r["bbox"])))
                if not close(z["transform"], tuple(r["transform"]), tol):
                    diffs.append("transform %s vs %s" % (z["transform"], tuple(r["transform"])))
                for k in ("number", "width", "height", "colorspace", "cs-name", "xres", "yres", "bpc", "size", "has-mask"):
                    if z[k] != r[k]:
                        diffs.append("%s %r vs %r" % (k, z[k], r[k]))
                if xrefs and z["xref"] != r.get("xref", 0):
                    diffs.append("xref %r vs %r" % (z["xref"], r.get("xref", 0)))
                if diffs:
                    problems.append("page %d block %d%s: %s" % (pno, r["number"], " (xrefs)" if xrefs else "", "; ".join(diffs)))
                if not xrefs:
                    stats["bbox_max_err"] = max(stats["bbox_max_err"], max(abs(a - b) for a, b in zip(z["bbox"], r["bbox"])))
    return problems


# ---------------------------------------------------------------------------
# Timing
# ---------------------------------------------------------------------------

def time_pymupdf(path, iterations):
    doc = pymupdf.open(path)
    best = float("inf")
    total = 0
    for _ in range(iterations):
        t = time.perf_counter()
        total = 0
        for i in range(doc.page_count):
            total += len(doc.load_page(i).get_image_info())
        best = min(best, time.perf_counter() - t)
    return best * 1000, total


def time_zig(zig, path, iterations):
    r = subprocess.run([zig, "time", path, str(iterations)], capture_output=True, text=True, check=True)
    return {d["op"]: d for d in map(json.loads, r.stdout.splitlines())}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", default=os.path.join(ROOT, "zig-out", "bin", "mupdf-image-info"))
    ap.add_argument("--tol", type=float, default=0.01)
    ap.add_argument("--time", type=int, default=5, help="timing iterations (0 to skip)")
    ap.add_argument("--keep", help="write the generated corpus here instead of a temp dir")
    args = ap.parse_args()

    out = args.keep or tempfile.mkdtemp(prefix="image_info_corpus_")
    os.makedirs(out, exist_ok=True)
    corpus = build_corpus(out)
    files = sorted(glob.glob(os.path.join(ROOT, "tests", "fixtures", "*.pdf")))
    # EPUB/FB2/HTML/TXT/DOCX are compiled out of zig-mupdf (README "Supported formats").
    files += sorted(f for f in glob.glob(os.path.join(ROOT, "tests", "fixtures", "formats", "*"))
                    if os.path.splitext(f)[1] not in (".epub", ".fb2", ".html", ".txt", ".docx"))
    files += [os.path.join(ROOT, "examples", "example.pdf")] + corpus

    print("PyMuPDF %s, MuPDF %s" % (pymupdf.VersionBind, pymupdf.VersionFitz))
    stats = {"pages": 0, "images": 0, "bbox_max_err": 0.0, "error_pages": 0}
    failed = 0
    for f in files:
        name = os.path.relpath(f, ROOT) if f.startswith(ROOT) else os.path.basename(f)
        try:
            pymupdf.open(f)
        except Exception as e:  # noqa: BLE001  (PyMuPDF cannot open it either)
            print("  %-44s skipped (PyMuPDF: %s)" % (name, str(e).splitlines()[0][:60]))
            continue
        before = dict(stats)
        problems = compare_file(args.zig, f, args.tol, stats)
        status = "OK" if not problems else ("SKIP" if problems[0].startswith("skipped") else "FAIL")
        if status == "FAIL":
            failed += 1
        print("  %-44s %-4s pages=%d images=%d" % (name, status, stats["pages"] - before["pages"], stats["images"] - before["images"]))
        for p in problems[:15]:
            print("      " + p)

    print("\n%d pages, %d image entries compared; max bbox error %.2g; %d page(s) where both raise; "
          "%d file(s) with mismatches" % (stats["pages"], stats["images"], stats["bbox_max_err"],
                                          stats["error_pages"] // 2, failed))

    if args.time:
        print("\nTiming (best of %d, one pass over all pages, document already open):" % args.time)
        print("  %-26s %8s %14s %16s %8s" % ("file", "pages", "PyMuPDF ms", "getImageInfo ms", "countImages ms"))
        for f in [os.path.join(ROOT, "examples", "example.pdf"), os.path.join(ROOT, "tests", "fixtures", "image_info.pdf")] + corpus:
            py_ms, py_n = time_pymupdf(f, args.time)
            z = time_zig(args.zig, f, args.time)
            assert z["count_images"]["images"] == py_n == z["get_image_info"]["images"], (f, py_n, z)
            print("  %-26s %8d %14.2f %16.2f %14.2f" % (os.path.basename(f), z["count_images"]["pages"], py_ms,
                                                       z["get_image_info"]["ms"], z["count_images"]["ms"]))

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
