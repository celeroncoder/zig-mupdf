#!/usr/bin/env python3
"""PyMuPDF side of the hasDrawings / countDrawings parity check (KHU-24).

    python drawings_parity.py gen <outdir>
        Write the edge-case corpus (one PDF per case, see CASES).
    python drawings_parity.py fixture <out.pdf>
        Write tests/fixtures/drawings_sample.pdf (fuzz seed, see fixture()).
    python drawings_parity.py compare <mupdf-drawings-bench> <file|@listfile>...
        Run PyMuPDF get_drawings() and the Zig tool on every page and diff:
        bool(get_drawings()) vs hasDrawings, len(get_drawings()) vs countDrawings.
        Exits 1 on any mismatch. Files our build cannot open (formats compiled
        out, see README) are reported and skipped; set DRAWINGS_PASSWORD to
        unlock encrypted files in both tools.
    python drawings_parity.py time <file> <page> [iterations]
        Median per-call time of bool(get_drawings()) / len(get_drawings()).

The Zig tool is built by `zig build -Doptimize=ReleaseFast` as
zig-out/bin/mupdf-drawings-bench.
"""
import json
import os
import statistics
import subprocess
import sys
import time

import pymupdf

pymupdf.TOOLS.mupdf_display_errors(False)
pymupdf.TOOLS.mupdf_display_warnings(False)


# --------------------------------------------------------------------------
# Raw PDF writer for hand-written content streams
# --------------------------------------------------------------------------

def raw_pdf(content, resources="", extra=(), page_extra="", annots=None, catalog_extra=""):
    """One-page PDF. `extra` objects are numbered from 5. `content` may be a
    list of streams (becomes a /Contents array)."""
    contents = content if isinstance(content, list) else [content]
    objs = {}
    objs[1] = f"<< /Type /Catalog /Pages 2 0 R {catalog_extra} >>"
    objs[2] = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
    nxt = 5 + len(extra)
    content_refs = []
    for c in contents:
        data = c.encode("latin-1")
        objs[nxt] = b"<< /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"
        content_refs.append(f"{nxt} 0 R")
        nxt += 1
    annot_entry = f" /Annots [{annots}]" if annots else ""
    objs[3] = (f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] "
               f"/Resources << {resources} >> /Contents [{' '.join(content_refs)}]"
               f"{annot_entry} {page_extra} >>")
    objs[4] = "<< >>"
    for i, e in enumerate(extra):
        objs[5 + i] = e
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = {}
    for num in sorted(objs):
        offsets[num] = len(out)
        body = objs[num]
        if isinstance(body, str):
            body = body.encode("latin-1")
        out += b"%d 0 obj\n" % num + body + b"\nendobj\n"
    xref = len(out)
    size = max(objs) + 1
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for num in range(1, size):
        out += b"%010d 00000 n \n" % offsets[num]
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (size, xref)
    return bytes(out)


def stream(dict_body, data):
    data = data.encode("latin-1")
    return b"<< %s /Length %d >>\nstream\n" % (dict_body.encode(), len(data)) + data + b"\nendstream"


FONT = "/Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >>"
TEXT = "BT /F1 12 Tf 20 250 Td (Hello) Tj ET\n"

# Type 3 font whose glyph "a" is a filled square
TYPE3 = stream("", "500 0 0 0 500 500 d1 0 0 500 500 re f")
TYPE3_FONT = ("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 500 500] "
              "/FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /a 5 0 R >> "
              "/Encoding << /Type /Encoding /Differences [97 /a] >> "
              "/FirstChar 97 /LastChar 97 /Widths [500] >>")

PATTERN = stream("/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 "
                 "/BBox [0 0 10 10] /XStep 10 /YStep 10 /Resources << >>",
                 "0 0 5 5 re f 5 5 m 10 10 l S")
SHADING = ("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 300 0] "
           "/Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> >>")
FORM_WITH_PATH = stream("/Type /XObject /Subtype /Form /BBox [0 0 300 300]", "10 10 50 50 re f")
FORM_WITH_TEXT = stream(f"/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Resources << {FONT} >>", TEXT)
NESTED_FORM = stream("/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Resources << /XObject << /Fx 5 0 R >> >>",
                     "/Fx Do")
SMASK_FORM = stream("/Type /XObject /Subtype /Form /BBox [0 0 300 300] /Group << /S /Transparency /CS /DeviceGray >>",
                    "1 g 0 0 100 100 re f")
IMG_1x1 = stream("/Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80")


CASES = {
    # --- the service's corpus -------------------------------------------
    "empty": dict(content=""),
    "text_only": dict(content=TEXT, resources=FONT),
    "text_bg_rect": dict(content="0.9 g 0 0 300 300 re f 0 g " + TEXT, resources=FONT),
    "lines_table": dict(content="".join(f"20 {y} m 280 {y} l S " for y in range(40, 260, 20))
                        + "".join(f"{x} 40 m {x} 240 l S " for x in range(20, 300, 65))),
    "image_only": dict(content="q 100 0 0 100 50 50 cm /Im0 Do Q", resources="/XObject << /Im0 5 0 R >>",
                       extra=[IMG_1x1]),
    "inline_image_only": dict(content="q 100 0 0 100 50 50 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \x80 EI Q"),
    "form_xobject_path": dict(content="/Fx Do", resources="/XObject << /Fx 5 0 R >>", extra=[FORM_WITH_PATH]),
    "form_xobject_text": dict(content="/Fx Do", resources="/XObject << /Fx 5 0 R >>", extra=[FORM_WITH_TEXT]),
    "nested_form_path": dict(content="/Fy Do", resources="/XObject << /Fy 6 0 R >>",
                             extra=[FORM_WITH_PATH, NESTED_FORM]),
    # --- what counts and what does not ----------------------------------
    "moveto_only_fill": dict(content="10 10 m f"),
    "moveto_close_fill": dict(content="10 10 m h f"),
    "moveto_close_stroke": dict(content="10 10 m h S"),
    "path_no_paint": dict(content="10 10 100 100 re n"),
    "clip_only": dict(content="10 10 100 100 re W n"),
    "clip_then_text": dict(content="q 10 10 100 100 re W n " + TEXT + " Q", resources=FONT),
    "zero_size_rect_fill": dict(content="50 50 0 0 re f"),
    "zero_length_line": dict(content="1 J 50 50 m 50 50 l S"),
    "invisible_alpha0": dict(content="/G0 gs 10 10 100 100 re f",
                             resources="/ExtGState << /G0 << /ca 0 /CA 0 >> >>"),
    "white_on_white": dict(content="1 g 10 10 100 100 re f"),
    "off_page": dict(content="-500 -500 10 10 re f"),
    "clipped_away": dict(content="q 0 0 1 1 re W n 200 200 50 50 re f Q"),
    "zero_width_stroke": dict(content="0 w 10 10 m 100 100 l S"),
    "invisible_text_tr3": dict(content="BT 3 Tr /F1 12 Tf 20 250 Td (Hidden) Tj ET", resources=FONT),
    "stroked_text_tr1": dict(content="BT 1 Tr /F1 12 Tf 20 250 Td (Outline) Tj ET", resources=FONT),
    "clip_text_tr7": dict(content="BT 7 Tr /F1 12 Tf 20 250 Td (Clip) Tj ET", resources=FONT),
    "type3_text": dict(content="BT /T3 12 Tf 20 250 Td (aaa) Tj ET", resources="/Font << /T3 6 0 R >>",
                       extra=[TYPE3, TYPE3_FONT]),
    "shading_only": dict(content="/Sh0 sh", resources="/Shading << /Sh0 5 0 R >>", extra=[SHADING]),
    "pattern_fill": dict(content="/Pattern cs /P0 scn 10 10 100 100 re f",
                         resources="/Pattern << /P0 5 0 R >>", extra=[PATTERN]),
    "softmask_paths_image": dict(content="/G0 gs q 100 0 0 100 50 50 cm /Im0 Do Q",
                                 resources="/ExtGState << /G0 << /SMask << /S /Luminosity /G 5 0 R >> >> >> "
                                           "/XObject << /Im0 6 0 R >>",
                                 extra=[SMASK_FORM, IMG_1x1]),
    # fill/stroke merging (len(get_drawings()) only)
    "B_operator": dict(content="10 10 100 100 re B"),
    "fill_then_same_stroke": dict(content="10 10 100 100 re f 10 10 100 100 re S"),
    "stroke_then_same_fill": dict(content="10 10 100 100 re S 10 10 100 100 re f"),
    "quad_polygon_B": dict(content="10 10 m 100 10 l 100 100 l 10 100 l 10 10 l B"),
    "triangle_b": dict(content="10 10 m 100 10 l 50 100 l b"),
    "curve_B": dict(content="10 10 m 50 100 90 100 130 10 c B"),
    "many_subpaths_B": dict(content="10 10 20 20 re 50 50 20 20 re 100 10 m 120 40 l 140 10 l h B"),
    "rotated_page_B": dict(content="10 10 100 100 re B 10 10 m 100 10 l 100 100 l 10 100 l 10 10 l B",
                           page_extra="/Rotate 90"),
    "huge_ctm_close": dict(content="q 300000000000000000000000000000000000000 0 0 300000000000000000000000000000000000000 0 0 cm 10 0 0 10 0 0 cm 0 0 m h S 0 0 m 1 1 l S Q"),
    # content stream errors before the path
    "syntax_error_then_path": dict(content="10 10 m ) ] } 10 10 100 100 re f"),
    "missing_xobject_then_path": dict(content="/Missing Do 10 10 100 100 re f"),
    "grid_6_lines": dict(content="20 40 m 280 40 l S 20 60 m 280 60 l S 20 80 m 280 80 l S "
                                 "20 40 m 20 80 l S 150 40 m 150 80 l S 280 40 m 280 80 l S"),
    # optional content: a layer that is off is not run; one that is on is
    "hidden_ocg_path": dict(content="/OC /L0 BDC 10 10 100 100 re f EMC",
                            resources="/Properties << /L0 5 0 R >>",
                            extra=["<< /Type /OCG /Name (Hidden) >>"],
                            catalog_extra="/OCProperties << /OCGs [5 0 R] /D << /OFF [5 0 R] >> >>"),
    "visible_ocg_path": dict(content="/OC /L0 BDC 10 10 100 100 re f EMC",
                             resources="/Properties << /L0 5 0 R >>",
                             extra=["<< /Type /OCG /Name (Shown) >>"],
                             catalog_extra="/OCProperties << /OCGs [5 0 R] /D << /ON [5 0 R] >> >>"),
    # annotations whose appearance streams carry the paths
    "annot_hidden_flag": dict(content="", annots="5 0 R",
                              extra=["<< /Type /Annot /Subtype /Square /Rect [10 10 100 100] /F 2 /AP << /N 6 0 R >> >>",
                                     stream("/Type /XObject /Subtype /Form /BBox [0 0 90 90]", "0 0 90 90 re S")]),
}


def gen_pymupdf_cases(outdir):
    """Cases built with PyMuPDF's own drawing / annotation API."""
    paths = []

    def save(doc, name):
        p = os.path.join(outdir, name + ".pdf")
        doc.save(p)
        doc.close()
        paths.append(p)

    # text + drawings via the high-level API
    doc = pymupdf.open()
    page = doc.new_page()
    page.insert_text((72, 72), "Just text, nothing else")
    page = doc.new_page()
    page.draw_rect(page.rect, color=None, fill=(0.95, 0.95, 0.95))
    page.insert_text((72, 72), "Text on a background rect")
    page = doc.new_page()
    for i in range(10):
        page.draw_line((50, 100 + 20 * i), (500, 100 + 20 * i))
    page.insert_text((72, 72), "A table of lines")
    page = doc.new_page()
    page.insert_image(pymupdf.Rect(50, 50, 250, 250),
                      filename=os.path.join(ROOT, "tests/fixtures/formats/sample.png"))
    page = doc.new_page()  # empty
    save(doc, "pymupdf_basic")

    # one annotation type per page, on otherwise text-only pages
    doc = pymupdf.open()
    makers = [
        ("text", lambda p: p.add_text_annot((100, 100), "note")),
        ("freetext", lambda p: p.add_freetext_annot(pymupdf.Rect(50, 50, 250, 100), "free text")),
        ("highlight", lambda p: p.add_highlight_annot(pymupdf.Rect(70, 60, 200, 80))),
        ("underline", lambda p: p.add_underline_annot(pymupdf.Rect(70, 60, 200, 80))),
        ("square", lambda p: p.add_rect_annot(pymupdf.Rect(50, 50, 150, 150))),
        ("circle", lambda p: p.add_circle_annot(pymupdf.Rect(50, 50, 150, 150))),
        ("line", lambda p: p.add_line_annot((50, 50), (200, 200))),
        ("ink", lambda p: p.add_ink_annot([[(50, 50), (100, 120), (150, 60)]])),
        ("polygon", lambda p: p.add_polygon_annot([(50, 50), (150, 50), (100, 150)])),
        ("stamp", lambda p: p.add_stamp_annot(pymupdf.Rect(50, 50, 250, 120), 0)),
        ("redact", lambda p: p.add_redact_annot(pymupdf.Rect(50, 50, 150, 80))),
    ]
    for _, make in makers:
        page = doc.new_page()
        page.insert_text((72, 60), "Some text under an annotation")
        make(page)
    # form widgets
    for ftype in (pymupdf.PDF_WIDGET_TYPE_TEXT, pymupdf.PDF_WIDGET_TYPE_CHECKBOX,
                  pymupdf.PDF_WIDGET_TYPE_BUTTON):
        page = doc.new_page()
        w = pymupdf.Widget()
        w.field_type = ftype
        w.field_name = f"f{ftype}"
        w.rect = pymupdf.Rect(50, 50, 200, 80)
        if ftype == pymupdf.PDF_WIDGET_TYPE_TEXT:
            w.field_value = "value"
        page.add_widget(w)
    save(doc, "pymupdf_annots")

    # paths inside a form XObject (show_pdf_page wraps the source page in one)
    src = pymupdf.open()
    sp = src.new_page()
    sp.draw_rect(pymupdf.Rect(10, 10, 100, 100), color=(1, 0, 0))
    sp.draw_circle((200, 200), 40, fill=(0, 0, 1))
    doc = pymupdf.open()
    page = doc.new_page()
    page.show_pdf_page(page.rect, src, 0)
    src_text = pymupdf.open()
    src_text.new_page().insert_text((72, 72), "only text")
    page = doc.new_page()
    page.show_pdf_page(page.rect, src_text, 0)
    save(doc, "pymupdf_form_xobject")

    # vector-heavy page for timing: 20k stroked segments, 5k filled rects
    doc = pymupdf.open()
    page = doc.new_page()
    shape = page.new_shape()
    for i in range(20000):
        x = (i * 7) % 590
        y = (i * 13) % 830
        shape.draw_line((x, y), (x + 5, y + 3))
        shape.finish(color=(0, 0, 0), width=0.2)
    for i in range(5000):
        x = (i * 11) % 580
        y = (i * 17) % 820
        shape.draw_rect(pymupdf.Rect(x, y, x + 4, y + 4))
        shape.finish(fill=(i % 2, 0, 0), color=None)
    shape.commit()
    save(doc, "vector_heavy")

    # text-heavy page with the only path at the very end (has-mode worst case)
    doc = pymupdf.open()
    page = doc.new_page()
    for i in range(60):
        page.insert_text((20, 14 + 13 * i), "lorem ipsum dolor sit amet " * 4, fontsize=8)
    page.draw_line((10, 830), (580, 830))
    save(doc, "text_heavy_path_last")
    return paths


ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def gen(outdir):
    os.makedirs(outdir, exist_ok=True)
    paths = []
    for name, spec in CASES.items():
        p = os.path.join(outdir, f"raw_{name}.pdf")
        with open(p, "wb") as f:
            f.write(raw_pdf(**spec))
        paths.append(p)
    paths += gen_pymupdf_cases(outdir)
    for p in paths:
        print(p)


def fixture(path):
    """tests/fixtures/drawings_sample.pdf: a few vector-content cases in one
    uncompressed file, so the fuzzer (tests/fuzz.zig) mutates operators that
    reach the early exit of hasDrawings."""
    doc = pymupdf.open()
    for name in ("text_bg_rect", "many_subpaths_B", "nested_form_path", "pattern_fill",
                 "softmask_paths_image", "type3_text", "clip_then_text"):
        doc.insert_pdf(pymupdf.open("pdf", raw_pdf(**CASES[name])))
    page = doc.new_page(width=300, height=300)  # text + annotation only
    page.insert_text((20, 50), "Annotated")
    page.add_rect_annot(pymupdf.Rect(100, 100, 200, 200))
    doc.save(path, garbage=3, deflate=False)
    print(path, [len(p.get_drawings()) for p in pymupdf.open(path)])


# --------------------------------------------------------------------------
# Comparison
# --------------------------------------------------------------------------

def pymupdf_rows(path):
    try:
        doc = pymupdf.open(path)
    except Exception:
        return [(path, -1, "OPEN_ERR", "OPEN_ERR")]
    if doc.needs_pass and not doc.authenticate(os.environ.get("DRAWINGS_PASSWORD", "")):
        return [(path, -1, "LOCKED", "LOCKED")]
    rows = []
    try:
        n = doc.page_count
    except Exception:
        n = 0
    for i in range(n):
        try:
            page = doc.load_page(i)
        except Exception:
            rows.append((path, i, "ERR", "ERR"))
            continue
        try:
            d = page.get_drawings()
            rows.append((path, i, str(int(bool(d))), str(len(d))))
        except Exception:
            rows.append((path, i, "ERR", "ERR"))
    doc.close()
    return rows


def zig_rows(tool, paths):
    out = subprocess.run([tool, "list", *paths], check=True, capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        p, i, has, cnt = line.split("\t")
        rows.append((p, int(i), has, cnt))
    return rows


def compare(tool, paths):
    py = [r for p in paths for r in pymupdf_rows(p)]
    zg = []
    for k in range(0, len(paths), 50):  # keep argv short
        zg += zig_rows(tool, paths[k:k + 50])
    zmap = {(p, i): (h, c) for p, i, h, c in zg}
    unsupported = sorted(p for p, i, h, _ in zg if i == -1 and h == "OPEN_ERR")
    py = [r for r in py if r[0] not in unsupported]
    zmap = {k: v for k, v in zmap.items() if k[0] not in unsupported}
    for p in unsupported:
        print(f"SKIP (zig-mupdf cannot open: format compiled out?) {p}")
    pages = has_mismatch = count_mismatch = with_drawings = skipped = 0
    for p, i, h, c in py:
        zh, zc = zmap.get((p, i), ("MISSING", "MISSING"))
        if i == -1 and h == zh:  # locked in both
            print(f"SKIP ({h} in both) {p}")
            skipped += 1
            continue
        pages += 1
        with_drawings += h == "1"
        if h != zh:
            has_mismatch += 1
            print(f"HAS MISMATCH   {p} p{i}: pymupdf={h} zig={zh}")
        if c != zc:
            count_mismatch += 1
            print(f"COUNT MISMATCH {p} p{i}: pymupdf={c} zig={zc}")
    extra = set(zmap) - {(p, i) for p, i, _, _ in py}
    for k in sorted(extra):
        print(f"ONLY IN ZIG    {k}")
    print(json.dumps(dict(files=len(paths), pages=pages, pages_with_drawings=with_drawings,
                          skipped_files=skipped + len(unsupported), has_mismatches=has_mismatch,
                          count_mismatches=count_mismatch, zig_only_pages=len(extra),
                          pymupdf=pymupdf.VersionBind, mupdf=pymupdf.VersionFitz)))
    return 1 if has_mismatch or count_mismatch or extra else 0


def time_it(path, page_num, iterations):
    doc = pymupdf.open(path)
    page = doc.load_page(page_num)
    page.get_drawings()  # warm up
    samples = []
    for _ in range(iterations):
        t = time.perf_counter()
        r = bool(page.get_drawings())
        samples.append(time.perf_counter() - t)
    print(json.dumps(dict(op="bool(get_drawings())", result=r,
                          median_ms=round(statistics.median(samples) * 1e3, 4), iterations=iterations)))
    samples = []
    for _ in range(iterations):
        t = time.perf_counter()
        n = len(page.get_drawings())
        samples.append(time.perf_counter() - t)
    print(json.dumps(dict(op="len(get_drawings())", result=n,
                          median_ms=round(statistics.median(samples) * 1e3, 4), iterations=iterations)))


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    cmd = sys.argv[1]
    if cmd == "gen":
        gen(sys.argv[2])
    elif cmd == "fixture":
        fixture(sys.argv[2])
    elif cmd == "compare":
        paths = []
        for a in sys.argv[3:]:  # "@list.txt" = one path per line
            if a.startswith("@"):
                paths += [ln.rstrip("\n") for ln in open(a[1:]) if ln.strip()]
            else:
                paths.append(a)
        sys.exit(compare(sys.argv[2], paths))
    elif cmd == "time":
        time_it(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 50)
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
