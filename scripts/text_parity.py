#!/usr/bin/env python3
"""Check that zig-mupdf's PyMuPDF-layout plain text is byte-identical to PyMuPDF.

For every page of every document this compares

    page.get_text("text").encode("utf-8")                       (PyMuPDF)
    page.getTextAs(.text_pymupdf, a, TextOptions.pymupdf)       (zig-mupdf)

and the same with two non-default flag sets (see VARIANTS).

Usage (from the repository root, in a Python environment with PyMuPDF and
fontTools installed):

    zig build -Doptimize=ReleaseFast
    python scripts/text_parity.py check                 # fixtures, example, corpus
    python scripts/text_parity.py check DIR_OR_FILE...   # any other documents
    python scripts/text_parity.py generate OUT_DIR       # write the generated corpus
    python scripts/text_parity.py golden                 # rewrite tests/fixtures/pymupdf_text

zig-mupdf's text depends on two build options (-Dcjk-fonts, -Dhtml, see
docs/BUILD_OPTIONS.md). `check` asks the dump binary how it was built: with an
option off, the corpus document that needs it is reported as a known
difference instead of a failure, and the reflowable documents (HTML, EPUB,
FB2, TXT in tests/fixtures/pymupdf_text/reflowable) are left out when the
HTML engine is not built.

`golden` regenerates the corpus in tests/fixtures/pymupdf_text together with
the PyMuPDF output (`<name>.json`) that `zig build test` compares against.
The corpus needs the DejaVu fonts, and Noto Sans Devanagari and Noto Sans
Thai for two lines of the non-Latin page. Fonts are looked up in the system
font directories and in the directory named by TEXT_PARITY_FONTS; text whose
font is missing is left out with a note.
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile

import pymupdf

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GOLDEN_DIR = os.path.join(ROOT, "tests", "fixtures", "pymupdf_text")
# Reflowable documents (HTML, EPUB, FB2, TXT): only a `-Dhtml` build opens them.
REFLOW_DIR = os.path.join(GOLDEN_DIR, "reflowable")
DUMP_BIN = os.path.join(ROOT, "zig-out", "bin", "mupdf-text-parity-dump")
PASSWORDS = {"encrypted.pdf": "secret"}

T = pymupdf.TEXTFLAGS_TEXT
# name -> flags for get_text("text", flags=...); None is PyMuPDF's default.
VARIANTS = {
    "default": None,
    "dehyphenate": T | pymupdf.TEXT_DEHYPHENATE,
    "plain": T & ~(pymupdf.TEXT_PRESERVE_LIGATURES | pymupdf.TEXT_PRESERVE_WHITESPACE),
}

FONT_FILES = {
    "sans": "DejaVuSans.ttf",
    "serif": "DejaVuSerif.ttf",
    "devanagari": "NotoSansDevanagari-Regular.ttf",
    "thai": "NotoSansThai-Regular.ttf",
}
FONT_DIRS = [os.environ.get("TEXT_PARITY_FONTS", ""), "/usr/share/fonts", "/usr/local/share/fonts", os.path.expanduser("~/.fonts"), "/Library/Fonts"]

LOREM = (
    "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod "
    "tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim "
    "veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea "
    "commodo consequat. Duis aute irure dolor in reprehenderit in voluptate "
    "velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint "
    "occaecat cupidatat non proident, sunt in culpa qui officia deserunt "
    "mollit anim id est laborum. "
)
PANGRAMS = (
    "The quick brown fox jumps over the lazy dog. Pack my box with five dozen "
    "liquor jugs. How vexingly quick daft zebras jump! Sphinx of black "
    "quartz, judge my vow. "
)


def font_path(key):
    for top in FONT_DIRS:
        if not top:
            continue
        for folder, _, files in os.walk(top):
            if FONT_FILES[key] in files:
                return os.path.join(folder, FONT_FILES[key])
    return None


def note(msg):
    print(f"note: {msg}", file=sys.stderr)


def subset(font, text, metrics=None):
    """The glyphs of `text` from a font file (path or bytes), without hinting
    and layout tables, so that the committed fixtures stay small. `metrics`
    optionally overrides (ascender, descender) in font units."""
    import io

    from fontTools import subset as ft_subset
    from fontTools.ttLib import TTFont

    options = ft_subset.Options()
    options.hinting = False
    options.layout_features = []
    options.notdef_outline = True
    options.name_IDs = [1, 2, 4, 6]
    options.drop_tables += ["GSUB", "GPOS", "GDEF", "kern", "DSIG", "meta", "FFTM"]
    # recalcTimestamp=False keeps the output reproducible.
    tt = TTFont(io.BytesIO(font) if isinstance(font, bytes) else font, fontNumber=0, recalcTimestamp=False)
    sub = ft_subset.Subsetter(options)
    sub.populate(text=text + " ")
    sub.subset(tt)
    if metrics:
        asc, dsc = metrics
        tt["hhea"].ascent, tt["hhea"].descent = asc, dsc
        tt["OS/2"].sTypoAscender, tt["OS/2"].sTypoDescender = asc, dsc
        tt["OS/2"].usWinAscent, tt["OS/2"].usWinDescent = asc, -dsc
    out = io.BytesIO()
    tt.save(out)
    return out.getvalue()


# ----------------------------------------------------------------------------
# Corpus
# ----------------------------------------------------------------------------


def finish(doc):
    """Serialise deterministically, with whatever fonts MuPDF embedded in
    full (HTML layout, TextWriter) reduced to the glyphs in use."""
    doc.subset_fonts()
    data = doc.tobytes(garbage=4, deflate=True, no_new_id=True)
    doc.close()
    return data


def gen_columns():
    doc = pymupdf.open()
    # Two columns under a full-width heading.
    page = doc.new_page()
    page.insert_text((72, 60), "Two columns under one heading", fontsize=18, fontname="hebo")
    page.insert_textbox((72, 80, 290, 760), LOREM * 3 + PANGRAMS, fontsize=10, fontname="helv")
    page.insert_textbox((310, 80, 530, 760), PANGRAMS * 4 + LOREM, fontsize=10, fontname="tiro")
    # Three narrow justified columns.
    page = doc.new_page()
    for i, font in enumerate(("helv", "tiro", "cour")):
        x0 = 50 + i * 175
        page.insert_textbox((x0, 60, x0 + 160, 780), (LOREM + PANGRAMS) * 2, fontsize=8, fontname=font, align=pymupdf.TEXT_ALIGN_JUSTIFY)
    # Columns of unequal length with a footer and page number.
    page = doc.new_page()
    page.insert_textbox((60, 60, 280, 400), LOREM * 2, fontsize=11, fontname="helv")
    page.insert_textbox((320, 60, 540, 700), LOREM * 4, fontsize=11, fontname="helv")
    page.insert_text((60, 800), "Footer left", fontsize=8)
    page.insert_text((500, 800), "Page 3", fontsize=8)
    return finish(doc)


def gen_paragraphs():
    doc = pymupdf.open()
    page = doc.new_page()
    y = 50
    for align in (pymupdf.TEXT_ALIGN_LEFT, pymupdf.TEXT_ALIGN_JUSTIFY, pymupdf.TEXT_ALIGN_CENTER, pymupdf.TEXT_ALIGN_RIGHT):
        page.insert_textbox((72, y, 523, y + 170), LOREM * 2, fontsize=11, fontname="tiro", align=align)
        y += 185
    # Mixed sizes, tight and loose leading, a list and short lines.
    page = doc.new_page()
    page.insert_textbox((72, 50, 523, 200), LOREM, fontsize=7, fontname="helv", lineheight=1.0)
    page.insert_textbox((72, 210, 523, 420), LOREM, fontsize=14, fontname="helv", lineheight=1.8)
    page.insert_text((72, 450), "1. First item\n2. Second item\n\n3. After a blank line\n   indented continuation", fontsize=11)
    page.insert_text((72, 560), "A line with a trailing space \nAnother line", fontsize=11)
    page.insert_text((72, 620), "x", fontsize=40)
    page.insert_text((72, 640), "tiny text right below a huge glyph", fontsize=3)
    # Laid out by MuPDF's HTML engine: headings, lists, inline styles.
    page = doc.new_page()
    html = (
        "<h1>Heading one</h1><p>" + LOREM + "</p>"
        "<h2>Heading <i>two</i></h2><p style='text-align:justify'>" + PANGRAMS * 2 + "</p>"
        "<ul><li>first bullet</li><li>second <b>bold</b> bullet</li></ul>"
        "<p>x<sup>2</sup> + y<sub>i</sub> = z, see footnote<sup>1</sup>.</p>"
        "<table><tr><td>cell a1</td><td>cell b1</td></tr><tr><td>cell a2</td><td>cell b2</td></tr></table>"
    )
    page.insert_htmlbox((72, 50, 523, 790), html)
    return finish(doc)


def gen_hyphenation():
    doc = pymupdf.open()
    lines = [
        "Words broken at the end of a line are a clas-",
        "sic problem for text extraction: the hyphen-",
        "ated word has to be joined again by the read-",
        "er. A real hyphen, as in well-",
        "known, stays. An en dash \u2013",
        "is not a hyphen, and neither is a minus -",
        "5 at the end of a line.",
    ]
    # Soft hyphens (U+00AD) and a Unicode hyphen (U+2010) at line ends.
    soft = ["Soft hy\u00adphens in\u00ad", "side and at the end of a line\u00ad", "break", "Unicode hyphen at the line end\u2010", "ing here."]
    sans = font_path("sans")
    if not sans:
        note("hyphenation: no DejaVu Sans, soft hyphen lines left out")
    # Joining hyphenated lines depends on where the next line starts, so the
    # same content is repeated on rotated pages.
    for rot in (0, 90, 180, 270):
        page = doc.new_page()
        page.insert_text((72, 72), "\n".join(lines), fontsize=12, fontname="tiro")
        if sans:
            page.insert_font(fontname="F0", fontbuffer=subset(sans, "".join(soft)))
            page.insert_text((72, 260), "\n".join(soft), fontsize=12, fontname="F0")
        # A narrow justified column, where lines end in hyphens by chance.
        page.insert_textbox((320, 300, 440, 800), "state-of-the-art self-contained well-being mother-in-law twenty-one co-operate re-enter " * 4, fontsize=10, fontname="helv", align=pymupdf.TEXT_ALIGN_JUSTIFY)
        # A hyphenated word broken across two blocks, and a hyphen that ends
        # the last line of the page.
        page.insert_text((72, 420), "End of the first para-", fontsize=12)
        page.insert_text((72, 480), "graph in a new block.", fontsize=12)
        page.insert_text((72, 560), "The line ends with a hyphen-", fontsize=12)
        page.set_rotation(rot)
    return finish(doc)


def gen_ligatures():
    sans, serif = font_path("sans"), font_path("serif")
    if not (sans and serif):
        note("ligatures: DejaVu fonts not found, file left out")
        return None
    doc = pymupdf.open()
    page = doc.new_page()
    text = (
        "Ligature glyphs: \ufb01 \ufb02 \ufb00 \ufb03 \ufb04 \ufb05 \ufb06\n"
        "In words: of\ufb01ce, \ufb02oor, a\ufb00air, e\ufb03cient, wa\ufb04e, \ufb01\ufb02\n"
        "Without them: office, floor, affair, efficient, waffle\n"
        "Other composed letters: \u00e6 \u0153 \u00df \u0133 \u01c6 \u00c6 \u0152\n"
        "Combining marks: e\u0301 a\u0308 n\u0303 and precomposed \u00e9 \u00e4 \u00f1\n"
        "Line ending in a ligature: stu\ufb00\n"
        "\ufb01rst glyph of the line is a ligature"
    )
    para = "The o\ufb03ce \ufb02oor was \ufb01lled with \ufb02u\ufb00y sta\ufb00 sni\ufb03ng wa\ufb04es. "
    page.insert_font(fontname="F0", fontbuffer=subset(sans, text))
    page.insert_font(fontname="F1", fontbuffer=subset(serif, text + para))
    page.insert_text((72, 72), text, fontsize=12, fontname="F0")
    page.insert_text((72, 260), text, fontsize=12, fontname="F1")
    page.insert_textbox((72, 440, 300, 700), para * 5, fontsize=11, fontname="F1", align=pymupdf.TEXT_ALIGN_JUSTIFY)
    return finish(doc)


def gen_whitespace():
    doc = pymupdf.open()
    page = doc.new_page()
    sans = font_path("sans")
    page.insert_text((72, 60), "single  double   triple    spaces", fontsize=12)
    page.insert_text((72, 80), "   leading spaces and trailing spaces   ", fontsize=12)
    page.insert_text((72, 100), " ", fontsize=12)
    page.insert_text((72, 120), "       ", fontsize=12)
    if sans:
        spaces = [
            "no-break\u00a0space, en\u2002space, em\u2003space, thin\u2009space, narrow\u202fnbsp",
            "ideographic\u3000space, figure\u2007space, zero\u200bwidth, word\u2060joiner",
            "tab\there and line separator\u2028here",
        ]
        page.insert_font(fontname="F0", fontbuffer=subset(sans, "".join(spaces)))
        for i, line in enumerate(spaces):
            page.insert_text((72, 150 + 20 * i), line, fontsize=12, fontname="F0")
    else:
        note("whitespace: no DejaVu Sans, Unicode space lines left out")
    # Words placed one by one with no space characters: gaps of growing width.
    x = 72.0
    for i, word in enumerate(["gaps", "of", "growing", "width", "between", "separately", "placed", "words"]):
        page.insert_text((x, 240), word, fontsize=12)
        x += pymupdf.get_text_length(word, fontsize=12) + i * 0.9
    # Letter-spaced and word-spaced text, kerning arrays, horizontal scaling.
    stream = b"""
BT /helv 12 Tf 72 560 Td 3 Tc (letterspaced) Tj ET
BT /helv 12 Tf 72 540 Td 0 Tc 12 Tw (wide word spacing here) Tj ET
BT /helv 12 Tf 72 520 Td [(ker) -80 (ning) -400 (gap) -1200 (far) 30 (tight)] TJ ET
BT /helv 12 Tf 72 500 Td 50 Tz (condensed text) Tj 200 Tz ( expanded) Tj ET
BT /helv 12 Tf 72 480 Td (rise) Tj 5 Ts (up) Tj -5 Ts (down) Tj 0 Ts (level) Tj ET
BT /helv 12 Tf 72 460 Td (A) Tj 40 0 Td (B) Tj 40 0 Td (C) Tj 0 -14 Td (D) Tj ET
BT /helv 12 Tf 72 420 Td (over) Tj -24 0 Td (over) Tj ET
BT /helv 12 Tf 1 0 0 1 72 400 Tm (same line,) Tj 1 0 0 1 150 400.4 Tm (slightly raised) Tj ET
BT /helv 12 Tf 1 0 0 1 300 400 Tm (right part first) Tj 1 0 0 1 200 400 Tm (left part second) Tj ET
"""
    page.insert_font(fontname="helv")
    xref = doc.get_new_xref()
    doc.update_object(xref, "<<>>")
    doc.update_stream(xref, stream)
    page.set_contents(xref) if not page.get_contents() else doc.xref_set_key(page.xref, "Contents", "[%s %d 0 R]" % (" ".join(f"{x} 0 R" for x in page.get_contents()), xref))
    return finish(doc)


def gen_rotated():
    doc = pymupdf.open()

    def content(page, label):
        page.insert_text((60, 60), f"{label}: heading line", fontsize=16, fontname="hebo")
        page.insert_textbox((60, 80, 280, 400), LOREM * 2, fontsize=10, fontname="helv")
        page.insert_textbox((300, 80, 520, 400), PANGRAMS * 3, fontsize=10, fontname="tiro", align=pymupdf.TEXT_ALIGN_JUSTIFY)
        page.insert_text((60, 440), "bottom-left note", fontsize=9)
        page.insert_text((2, 12), "at the top-left corner", fontsize=9)
        page.insert_text((470, 838), "at the bottom-right corner, running off the page", fontsize=9)

    for rot in (90, 180, 270):
        page = doc.new_page()
        content(page, f"Rotate {rot}")
        page.set_rotation(rot)
    # Non-integer page size with an offset CropBox, rotated.
    for rot in (0, 90, 270):
        page = doc.new_page(width=595.276, height=841.89)
        content(page, f"A4 crop, rotate {rot}")
        page.set_cropbox(pymupdf.Rect(20.3, 30.7, 560.1, 800.9))
        page.set_rotation(rot)
    # Origin away from (0, 0).
    page = doc.new_page()
    content(page, "Shifted MediaBox, rotate 90")
    doc.xref_set_key(page.xref, "MediaBox", "[-100.5 -50.25 494.5 791.75]")
    page.set_rotation(90)
    # /Rotate values that need normalising: 450 is 90, -90 is 270, 360 is 0.
    for raw in ("450", "-90", "360", "90.0"):
        page = doc.new_page()
        content(page, f"Raw Rotate {raw}")
        doc.xref_set_key(page.xref, "Rotate", raw)
    # Not a multiple of 90: PyMuPDF leaves it alone and MuPDF snaps it to 90.
    page = doc.new_page()
    content(page, "Raw Rotate 45")
    doc.xref_set_key(page.xref, "Rotate", "45")
    # /Rotate inherited from the page tree.
    page = doc.new_page()
    content(page, "Inherited Rotate 180")
    parent = doc.xref_get_key(page.xref, "Parent")[1].split()[0]
    inherited_page_xref = page.xref
    # Text drawn at an angle on unrotated and rotated pages.
    for page_rot in (0, 90):
        page = doc.new_page()
        for rot in (0, 90, 180, 270):
            page.insert_text((300, 400), f"  text rotated by {rot} degrees", fontsize=12, rotate=rot)
        for angle in (15, 30, 45, 60, -20):
            page.insert_text((300, 150), f"   slanted {angle}", fontsize=11, morph=(pymupdf.Point(300, 150), pymupdf.Matrix(angle)))
        page.insert_textbox((50, 500, 250, 800), LOREM, fontsize=10, rotate=90)
        page.insert_textbox((300, 500, 550, 800), LOREM, fontsize=10, rotate=180)
        page.set_rotation(page_rot)
    data = doc.tobytes(garbage=0, deflate=True, no_new_id=True)
    doc.close()
    # Move /Rotate of the "inherited" page to a /Pages node of its own, so
    # the value is found by inheritance only.
    doc = pymupdf.open("pdf", data)
    kid = inherited_page_xref
    node = doc.get_new_xref()
    doc.update_object(node, f"<</Type/Pages/Count 1/Kids[{kid} 0 R]/Parent {parent} 0 R/Rotate 180>>")
    kids = doc.xref_get_key(int(parent), "Kids")[1]
    doc.xref_set_key(int(parent), "Kids", kids.replace(f"{kid} 0 R", f"{node} 0 R"))
    doc.xref_set_key(kid, "Parent", f"{node} 0 R")
    out = doc.tobytes(garbage=0, deflate=True, no_new_id=True)
    doc.close()
    return out


def gen_empty():
    doc = pymupdf.open()
    doc.new_page()  # nothing at all
    page = doc.new_page()  # vector graphics only
    page.draw_rect((100, 100, 300, 200), color=(0, 0, 1), fill=(0.9, 0.9, 1))
    page.draw_line((50, 50), (500, 700))
    page = doc.new_page()  # an image only
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, 16, 16), False)
    pix.set_rect(pix.irect, (200, 30, 30))
    page.insert_image((100, 100, 300, 300), pixmap=pix)
    page = doc.new_page()  # only spaces
    page.insert_text((72, 72), "     ", fontsize=12)
    page = doc.new_page()  # text entirely off the page
    page.insert_text((-500, 100), "left of the page", fontsize=12)
    page.insert_text((100, 2000), "below the page", fontsize=12)
    page = doc.new_page()  # empty content stream object
    xref = doc.get_new_xref()
    doc.update_object(xref, "<<>>")
    doc.update_stream(xref, b" ")
    page.set_contents(xref)
    page = doc.new_page(width=1, height=1)  # smallest page
    page = doc.new_page()  # one character
    page.insert_text((72, 72), "x", fontsize=12)
    return finish(doc)


def gen_nonlatin():
    sans = font_path("sans")
    if not sans:
        note("nonlatin: DejaVu Sans not found, file left out")
        return None
    doc = pymupdf.open()
    page = doc.new_page()
    text = (
        "Russian: Съешь же ещё этих мягких французских булок, да выпей чаю.\n"
        "Ukrainian: Чуєш їх, доцю, га? Кумедна ж ти, прощайся без ґольфів!\n"
        "Greek: Ξεσκεπάζω την ψυχοφθόρα βδελυγμία.\n"
        "Polish: Zażółć gęślą jaźń. Czech: Příliš žluťoučký kůň.\n"
        "Vietnamese: Tiếng Việt có nhiều dấu. Turkish: İstanbul'da ışık.\n"
        "Symbols: € £ ¥ © ® ™ ‰ ← → ∑ √ ∞ ≠ ≤ ≥ ± × ÷ ° • … “hi” ‘x’\n"
        "Armenian: Բել դղյակի. Georgian: ვეპხის ტყაოსანი.\n"
    )
    cyrillic = "В чащах юга жил бы цитрус? Да, но фальшивый экземпляр! "
    # Right-to-left scripts, stored in logical order.
    rtl = [
        "Hebrew: שלום עולם, זה מבחן.",
        "Arabic: مرحبا بالعالم 123 abc",
        "אבג mixed abc דהו 123 زين",
    ]
    hebrew = "זוהי פסקה ארוכה בעברית שנשברת לכמה שורות בתוך תיבה צרה. "
    astral = "Astral: \U0001d400\U0001d401\U0001d402 \U0001d7ce\U0001d7cf and BMP again"
    sans_font = subset(sans, text + cyrillic + "".join(rtl) + hebrew + astral)
    page.insert_font(fontname="F0", fontbuffer=sans_font)
    page.insert_text((60, 60), text, fontsize=11, fontname="F0")
    page.insert_textbox((60, 220, 300, 500), cyrillic * 6, fontsize=10, fontname="F0", align=pymupdf.TEXT_ALIGN_JUSTIFY)
    for i, line in enumerate(rtl):
        page.insert_text((320, 240 + 20 * i), line, fontsize=12, fontname="F0")
    page.insert_textbox((320, 300, 540, 420), hebrew * 2, fontsize=11, fontname="F0", align=pymupdf.TEXT_ALIGN_RIGHT)

    # CJK and Hangul in an embedded font.
    page = doc.new_page()
    lines = [
        "中文：你好，世界。这是一个测试文档。",
        "日本語：こんにちは世界。カタカナと漢字。",
        "한국어: 안녕하세요 세계. 테스트 문서입니다.",
        "Mixed Latin and 漢字 with full-width ＡＢＣ１２３ and 　 ideographic space",
    ]
    classic = "天地玄黄，宇宙洪荒。日月盈昃，辰宿列张。寒来暑往，秋收冬藏。闰余成岁，律吕调阳。"
    cjk = pymupdf.Font(fontbuffer=subset(pymupdf.Font("cjk").buffer, "".join(lines) + classic))
    tw = pymupdf.TextWriter(page.rect)
    for i, line in enumerate(lines):
        tw.append((60, 60 + 20 * i), line, font=cjk, fontsize=12)
    tw.fill_textbox((60, 140, 300, 400), classic * 3, font=cjk, fontsize=11)
    tw.write_text(page)

    # Scripts that need shaping (stored unshaped here), and characters
    # outside the BMP.
    page = doc.new_page()
    y = 60
    for key, label, sample in (
        ("devanagari", "Hindi", "नमस्ते दुनिया। यह एक परीक्षण है।"),
        ("thai", "Thai", "สวัสดีชาวโลก นี่คือการทดสอบ"),
    ):
        path = font_path(key)
        if not path:
            note(f"nonlatin: no font for {label}, line left out")
            continue
        tw = pymupdf.TextWriter(page.rect)
        tw.append((60, y), sample, font=pymupdf.Font(fontbuffer=subset(path, sample)), fontsize=14)
        tw.write_text(page)
        page.insert_text((60, y + 16), f"({label} above)", fontsize=9)
        y += 50
    # Mathematical alphanumerics (U+1D400...), outside the BMP.
    tw = pymupdf.TextWriter(page.rect)
    tw.append((60, y), astral, font=pymupdf.Font(fontbuffer=sans_font), fontsize=14)
    tw.write_text(page)
    return finish(doc)


def gen_vertical():
    """Vertical writing (wmode 1) in an embedded font: the Identity-H
    encoding PyMuPDF writes is switched to Identity-V."""
    doc = pymupdf.open()
    page = doc.new_page()
    columns = ["日本語の縦書き", "縦です。こんにちは", "上端を越える"]
    font = pymupdf.Font(fontbuffer=subset(pymupdf.Font("cjk").buffer, "".join(columns)))
    tw = pymupdf.TextWriter(page.rect)
    for i, column in enumerate(columns):
        tw.append((500 - 40 * i, 60 if i < 2 else 8), column, font=font, fontsize=14)
    tw.write_text(page)
    page.insert_text((72, 700), "A horizontal line on the same page", fontsize=12)
    xref = next(f[0] for f in page.get_fonts() if f[2] == "Type0")
    doc.xref_set_key(xref, "Encoding", "/Identity-V")
    return finish(doc)


def gen_cjk_not_embedded():
    """CJK text in fonts that are not embedded and use predefined CMaps.
    A KNOWN DIFFERENCE: this needs a CJK fallback font in the MuPDF build
    (PyMuPDF bundles Droid Sans Fallback, zig-mupdf has none)."""
    doc = pymupdf.open()
    page = doc.new_page()
    page.insert_text((72, 60), "Latin text in Helvetica on the same page", fontsize=12)
    page.insert_text((72, 100), "简体中文 china-s 非嵌入", fontsize=12, fontname="china-s")
    page.insert_text((72, 120), "繁體中文 china-t 非嵌入", fontsize=12, fontname="china-t")
    page.insert_text((72, 140), "日本語 japan ひらがな", fontsize=12, fontname="japan")
    page.insert_text((72, 160), "한국어 korea 한글", fontsize=12, fontname="korea")
    return finish(doc)


def stream_obj(data, extra=b""):
    return b"<<" + extra + b"/Length %d>>\nstream\n" % len(data) + data + b"\nendstream"


def raw_pdf(objects):
    """Assemble a PDF from object bodies; object 1 must be the catalog."""
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for num, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % num + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    for off in offsets:
        out += b"%010d 00000 n \n" % off
    out += b"trailer\n<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    return bytes(out)


def tounicode(pairs):
    body = b"".join(b"<%02X> <%s>\n" % (code, dst.encode()) for code, dst in pairs)
    return (
        b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n"
        b"/CMapName /T def /CMapType 2 def\n1 begincodespacerange <00> <FF> endcodespacerange\n"
        b"%d beginbfchar\n" % len(pairs) + body + b"endbfchar\nendcmap CMapName currentdict /CMap defineresource pop end end\n"
    )


def gen_special_chars():
    """Hand-written PDF: unmapped glyphs, odd ToUnicode targets, Type 3 font
    metrics, /ActualText, invisible text, text in a form XObject."""
    glyph = b"600 0 0 0 500 700 d1 0 0 500 700 re f"
    # Codes A..P mapped by ToUnicode to characters that stress the writer.
    mapped = [
        (0x41, "0041"),  # A
        (0x42, "005C"),  # backslash
        (0x43, "0009"),  # tab
        (0x44, "000A"),  # line feed
        (0x45, "0000"),  # NUL
        (0x46, "000D"),  # carriage return
        (0x47, "007F"),  # DEL
        (0x48, "0085"),  # C1 control
        (0x49, "00A0"),  # no-break space
        (0x4A, "D83DDE00"),  # U+1F600 as a surrogate pair
        (0x4B, "006600660069"),  # one glyph, three characters
        (0x4C, "D800"),  # lone high surrogate
        (0x4D, "DC00"),  # lone low surrogate
        (0x4E, "FFFD"),  # replacement character itself
        (0x4F, "FEFF"),  # BOM / zero width no-break space
        (0x50, "0020"),  # space
    ]
    names = b" ".join(b"/zz%d" % i for i in range(16))
    charprocs = b"<<" + b"".join(b"/zz%d 9 0 R" % i for i in range(16)) + b">>"
    t3 = lambda bbox, extra: (
        b"<</Type/Font/Subtype/Type3/FontBBox[" + bbox + b"]/FontMatrix[0.001 0 0 0.001 0 0]"
        b"/CharProcs " + charprocs + b"/Encoding<</Type/Encoding/Differences[65 " + names + b"]>>"
        b"/FirstChar 65/LastChar 80/Widths[" + b"600 " * 16 + b"]" + extra + b">>"
    )
    content = b"""
BT /F1 12 Tf 72 780 Td (unmapped: ) Tj /F2 12 Tf (ABC) Tj /F1 12 Tf ( end) Tj ET
BT /F3 12 Tf 72 750 Td (AAB) Tj ET
BT /F3 12 Tf 72 730 Td (ACA) Tj ET
BT /F3 12 Tf 72 710 Td (ADA) Tj ET
BT /F3 12 Tf 72 690 Td (AAD) Tj ET
BT /F3 12 Tf 72 670 Td (D) Tj ET
BT /F3 12 Tf 72 650 Td (AEA) Tj ET
BT /F3 12 Tf 72 630 Td (AAE) Tj ET
BT /F3 12 Tf 72 610 Td (E) Tj ET
BT /F3 12 Tf 72 590 Td (AFAGAHAIA) Tj ET
BT /F3 12 Tf 72 570 Td (AJAKA) Tj ET
BT /F3 12 Tf 72 550 Td (ALAMANAOA) Tj ET
BT /F3 12 Tf 72 530 Td (APPA  A) Tj ET
BT /F3 12 Tf 72 510 Td (AL) Tj ET
BT /F3 12 Tf 72 490 Td (J) Tj ET
BT /F1 12 Tf 72 460 Td (literal \\\\u0041 and \\\\U0001F600 and C:\\\\new\\\\table) Tj ET
BT /F1 12 Tf 72 440 Td (before ) Tj /Span <</ActualText (replacement text)>> BDC (hidden glyphs) Tj EMC ( after) Tj ET
BT /F1 12 Tf 72 420 Td /Span <</ActualText <FEFF00E400F600FC2603>>> BDC (x) Tj EMC ET
BT /F1 12 Tf 72 400 Td 3 Tr (invisible text, render mode 3) Tj 0 Tr ( visible again) Tj ET
BT /F1 0 Tf 72 380 Td (zero size text) Tj ET
BT /F1 12 Tf 72 360 Td () Tj (after an empty string) Tj ET
BT /F1 12 Tf -1 0 0 1 300 340 Tm (mirrored text) Tj ET
BT /F1 12 Tf 1 0 0 -1 72 320 Tm (upside down text) Tj ET
BT /F1 12 Tf 72 300 Td (Latin-1 bytes: \\344\\366\\374\\337\\351\\250\\200) Tj ET
q 72 250 100 30 re W n BT /F1 12 Tf 72 260 Td (inside clip) Tj 200 0 Td (outside clip) Tj ET Q
/X1 Do
BT /F4 12 Tf 72 200 Td (ABAB) Tj ET
BT /F4 12 Tf 72 180 Td (PAPA) Tj ET
BT /F5 12 Tf 72 150 Td (ABAB) Tj ET
BT /F6 12 Tf 72 120 Td (\\001\\002\\000) Tj ET
BT /F6 12 Tf 72 100 Td (\\000\\001) Tj ET
BT /F6 12 Tf 72 80 Td (\\000) Tj ET
BT /F1 12 Tf 72 60 Td (last line) Tj ET
"""
    form = b"BT /F1 12 Tf 72 230 Td (text inside a form XObject) Tj ET"
    objects = [
        b"<</Type/Catalog/Pages 2 0 R>>",
        b"<</Type/Pages/Count 1/Kids[3 0 R]>>",
        b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Contents 4 0 R/Resources<</Font<</F1 5 0 R/F2 6 0 R/F3 7 0 R/F4 10 0 R/F5 12 0 R/F6 13 0 R>>/XObject<</X1 11 0 R>>>>>>",
        stream_obj(content),
        b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>",
        t3(b"0 0 750 750", b""),  # F2: no ToUnicode, unknown glyph names
        t3(b"0 0 750 750", b"/ToUnicode 8 0 R"),  # F3: ToUnicode above
        stream_obj(tounicode(mapped)),
        stream_obj(glyph),
        t3(b"0 -200 1000 900", b"/ToUnicode 8 0 R"),  # F4: tall font box
        stream_obj(form, b"/Type/XObject/Subtype/Form/BBox[0 0 595 842]/Resources<</Font<</F1 5 0 R>>>>"),
        t3(b"0 0 0 0", b"/ToUnicode 8 0 R"),  # F5: empty font box
        # F6: codes 0..2 with no Unicode. With TEXT_CID_FOR_UNKNOWN_UNICODE
        # code 0 becomes U+0000, after which PyMuPDF does not end the line.
        b"<</Type/Font/Subtype/Type3/FontBBox[0 0 750 750]/FontMatrix[0.001 0 0 0.001 0 0]"
        b"/CharProcs<</zz0 9 0 R/zz1 9 0 R/zz2 9 0 R>>/Encoding<</Type/Encoding/Differences[0/zz0/zz1/zz2]>>"
        b"/FirstChar 0/LastChar 2/Widths[600 600 600]>>",
    ]
    return raw_pdf(objects)


def gen_edges():
    """Text on and across every page edge, with a CropBox and a clip path,
    in fonts with ordinary and with unusually small vertical metrics."""
    doc = pymupdf.open()
    fonts = [("helv", None)]
    sans = font_path("sans")
    if sans:
        # DejaVu Sans with an ascender - descender below 1, which makes
        # PyMuPDF rebuild the character boxes it tests against the page.
        chars = "TBLRtblr0123456789 a long line that starts left of the page and continues well inside it runs off the right edge safely"
        fonts.append(("small", subset(sans, chars, metrics=(1100, -300))))
    else:
        note("edges: no DejaVu Sans, small-metrics font left out")

    def sweep(page, fontname):
        w, h = page.rect.width, page.rect.height
        for i in range(12):
            d = i * 2.5 - 12
            page.insert_text((60 + i * 40, d + 9), f"T{i}", fontsize=10, fontname=fontname)  # top edge
            page.insert_text((60 + i * 40, h + d), f"B{i}", fontsize=10, fontname=fontname)  # bottom edge
            page.insert_text((d - 8, 60 + i * 40), f"L{i}", fontsize=10, fontname=fontname)  # left edge
            page.insert_text((w + d - 8, 80 + i * 40), f"R{i}", fontsize=10, fontname=fontname)  # right edge
        page.insert_text((-20, 600), "a long line that starts left of the page and continues well inside it", fontsize=10, fontname=fontname)
        page.insert_text((w - 150, 640), "a long line that runs off the right edge of the page", fontsize=10, fontname=fontname)
        page.insert_text((200, 300), "safely inside", fontsize=10, fontname=fontname)

    for fontname, data in fonts:
        for crop in (None, pymupdf.Rect(40.5, 50.25, 500.75, 700.5)):
            for rot in (0, 90):
                page = doc.new_page()
                if data:
                    page.insert_font(fontname=fontname, fontbuffer=data)
                sweep(page, fontname)
                if crop:
                    # Same sweep again on the edges of the CropBox.
                    for i in range(12):
                        d = i * 2.5 - 12
                        page.insert_text((crop.x0 + 60 + i * 30, crop.y0 + d + 9), f"t{i}", fontsize=10, fontname=fontname)
                        page.insert_text((crop.x0 + 60 + i * 30, crop.y1 + d), f"b{i}", fontsize=10, fontname=fontname)
                        page.insert_text((crop.x0 + d - 8, crop.y0 + 60 + i * 30), f"l{i}", fontsize=10, fontname=fontname)
                        page.insert_text((crop.x1 + d - 8, crop.y0 + 80 + i * 30), f"r{i}", fontsize=10, fontname=fontname)
                    page.set_cropbox(crop)
                page.set_rotation(rot)
                page.clean_contents()  # one content stream instead of ~100
    return finish(doc)


def gen_annots():
    doc = pymupdf.open()
    for rot in (0, 90, 180):
        page = doc.new_page()
        page.insert_text((72, 72), f"Page text above the annotations (rotate {rot})", fontsize=12)
        page.insert_textbox((72, 90, 300, 200), LOREM, fontsize=9)
        page.set_rotation(rot)
        # Annotation coordinates are in the rotated page's space.
        r = page.rect
        page.add_freetext_annot(pymupdf.Rect(50, 300, 250, 360) & r, "Free text annotation\nwith two lines", fontsize=11)
        page.add_text_annot((300, 300), "Sticky note contents are not page text")
        page.add_highlight_annot(pymupdf.Rect(60, 60, 200, 80) & r)
        page.add_stamp_annot(pymupdf.Rect(300, 400, 450, 450) & r, stamp=0)
        widget = pymupdf.Widget()
        widget.field_name = f"name{rot}"
        widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
        widget.field_value = f"Filled-in field value {rot}"
        widget.rect = pymupdf.Rect(50, 450, 250, 475)
        page.add_widget(widget)
        widget = pymupdf.Widget()
        widget.field_name = f"multi{rot}"
        widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
        widget.field_flags = pymupdf.PDF_TX_FIELD_IS_MULTILINE
        widget.field_value = "A multi-line field value that is long enough to wrap inside its box"
        widget.rect = pymupdf.Rect(50, 500, 200, 560)
        page.add_widget(widget)
        widget = pymupdf.Widget()
        widget.field_name = f"check{rot}"
        widget.field_type = pymupdf.PDF_WIDGET_TYPE_CHECKBOX
        widget.field_value = True
        widget.rect = pymupdf.Rect(300, 500, 315, 515)
        page.add_widget(widget)
    # Annotations whose appearance stream is missing: MuPDF may have to
    # synthesise it, or draws nothing.
    for rot in (0, 270):
        page = doc.new_page()
        page.insert_text((72, 72), f"Annotations without an appearance stream (rotate {rot})", fontsize=12)
        page.set_rotation(rot)
        annot = page.add_freetext_annot((50, 200, 300, 250), "Free text with no appearance", fontsize=11)
        doc.xref_set_key(annot.xref, "AP", "null")
        widget = pymupdf.Widget()
        widget.field_name = f"noap{rot}"
        widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
        widget.field_value = "Field value with no appearance"
        widget.rect = pymupdf.Rect(50, 300, 300, 325)
        page.add_widget(widget)
        for w in page.widgets():
            doc.xref_set_key(w.xref, "AP", "null")
    data = doc.tobytes(garbage=3, deflate=True, no_new_id=True)
    doc.close()
    return data


def gen_styles():
    doc = pymupdf.open()
    page = doc.new_page()
    # Style changes inside one line.
    x = 72.0
    for text, font, size in (("Regular ", "helv", 12), ("bold ", "hebo", 12), ("italic ", "heit", 12), ("mono ", "cour", 12), ("serif ", "tiro", 12), ("BIG ", "helv", 20), ("small", "helv", 6)):
        page.insert_text((x, 72), text, fontsize=size, fontname=font)
        x += pymupdf.get_text_length(text, fontname=font, fontsize=size)
    # Superscripts, subscripts and footnote marks.
    page.insert_text((72, 110), "E = mc", fontsize=12)
    page.insert_text((72 + pymupdf.get_text_length("E = mc", fontsize=12), 105), "2", fontsize=7)
    page.insert_text((150, 110), "H", fontsize=12)
    page.insert_text((159, 113), "2", fontsize=7)
    page.insert_text((163, 110), "O and a footnote", fontsize=12)
    page.insert_text((163 + pymupdf.get_text_length("O and a footnote", fontsize=12), 104), "[1]", fontsize=6)
    # A table: cells placed one by one, with numbers right-aligned.
    rows = [("Item", "Qty", "Price"), ("Widget, large", "12", "1,234.50"), ("Gadget", "3", "99.99"), ("", "", "1,334.49")]
    for r, row in enumerate(rows):
        for c, cell in enumerate(row):
            cx = (72, 250, 330)[c]
            if c:
                cx += 60 - pymupdf.get_text_length(cell, fontsize=10)
            page.insert_text((cx, 160 + r * 14), cell, fontsize=10)
    page.draw_line((72, 164), (400, 164))
    # Fake bold (the same text drawn twice with a small offset), a drop cap,
    # a dotted leader, a URL and an e-mail address.
    page.insert_text((72, 250), "Fake bold heading", fontsize=14)
    page.insert_text((72.3, 250), "Fake bold heading", fontsize=14)
    page.insert_text((72, 320), "D", fontsize=36, fontname="tiro")
    page.insert_textbox((100, 290, 400, 340), "rop cap paragraph: the first letter is three lines high and the text wraps beside it.", fontsize=10, fontname="tiro")
    page.insert_text((72, 370), "Chapter 1 " + "." * 60 + " 17", fontsize=10)
    page.insert_text((72, 390), "See https://example.com/a/very/long/path?query=1&x=y or mail someone@example.org.", fontsize=10)
    page.insert_text((72, 410), "Punctuation: \"quotes\" 'single' (parens) [brackets] {braces} <angle> a/b a\\b 50% #1 @home ~x ^y `z`", fontsize=10)
    # Text over an image and in different colours and opacity.
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, 8, 8), False)
    pix.set_rect(pix.irect, (230, 230, 120))
    page.insert_image((72, 440, 300, 480), pixmap=pix)
    page.insert_text((80, 465), "text over an image", fontsize=12, color=(0.8, 0, 0))
    page.insert_text((80, 500), "white text on white", fontsize=12, color=(1, 1, 1))
    page.insert_text((80, 520), "half transparent text", fontsize=12, fill_opacity=0.5)
    page.insert_text((80, 540), "outlined text", fontsize=12, render_mode=1)
    page.insert_text((80, 560), "hidden OCR-style text", fontsize=12, render_mode=3)
    return finish(doc)


def gen_long_document():
    """A multi-page document flowed by MuPDF's layout engine."""
    html = "".join(
        f"<h2>Section {i + 1}</h2><p style='text-align:justify'>{LOREM * (1 + i % 3)}</p><p>{PANGRAMS}</p>"
        + ("<ol><li>one</li><li>two</li><li>three</li></ol>" if i % 2 else "<blockquote>" + LOREM[:120] + "</blockquote>")
        for i in range(14)
    )
    story = pymupdf.Story(html)
    import io

    buf = io.BytesIO()
    writer = pymupdf.DocumentWriter(buf)
    mediabox = pymupdf.paper_rect("a5")
    where = mediabox + (36, 36, -36, -36)
    more = True
    while more:
        dev = writer.begin_page(mediabox)
        more, _ = story.place(where)
        story.draw(dev)
        writer.end_page()
    writer.close()
    doc = pymupdf.open("pdf", buf.getvalue())
    return finish(doc)


def gen_rich_text_no_appearance():
    """Form fields and free text annotations that have no appearance stream
    and need MuPDF's rich text layout to get one. A KNOWN DIFFERENCE: that
    layout is part of the HTML engine, which zig-mupdf compiles out."""
    doc = pymupdf.open()
    page = doc.new_page()
    page.insert_text((72, 72), "Page text above the fields", fontsize=12)
    # A read-only rich text field with a rich value (/RV) and no /V.
    widget = pymupdf.Widget()
    widget.field_name = "rich"
    widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
    widget.field_value = "x"
    widget.rect = pymupdf.Rect(72, 100, 300, 140)
    page.add_widget(widget)
    xref = next(page.widgets()).xref
    for key, value in (
        ("AP", "null"),
        ("V", "null"),
        ("Ff", str(1 | 1 << 25)),  # ReadOnly, RichText
        ("DS", "(font: Helvetica 9pt; text-align:center; color:#000000)"),
        ("RV", '(<body xmlns="http://www.w3.org/1999/xhtml"><p>Rich value line one</p><p>and line two</p></body>)'),
    ):
        doc.xref_set_key(xref, key, value)
    # A free text annotation with a default style string (/DS).
    annot = page.add_freetext_annot((72, 200, 300, 240), "Free text with a default style", fontsize=10)
    doc.xref_set_key(annot.xref, "AP", "null")
    doc.xref_set_key(annot.xref, "DS", "(font: Helvetica 10pt; color:#000000)")
    data = doc.tobytes(garbage=3, deflate=True, no_new_id=True)
    doc.close()
    return data


# Corpus documents whose text differs from PyMuPDF unless zig-mupdf is built
# with the named option (see "Known differences" in docs/FEATURE_PARITY.md):
# name -> (build option that removes the difference, reason). `check` reports
# them without failing when the option is off, and fails if the document
# matches although the option is off or differs although it is on.
KNOWN_DIFFERENCES = {
    "cjk_not_embedded.pdf": ("cjk_fonts", "no CJK fallback font in the build (-Dcjk-fonts=false)"),
    "rich_text_no_appearance.pdf": ("html", "no rich text layout in the build (-Dhtml=false)"),
}


def build_features(dump_bin):
    """Build options of the dump binary, e.g. {"cjk_fonts": True, "html": False}."""
    out = subprocess.run([dump_bin, "--features"], capture_output=True, text=True, check=True).stdout
    return {key: value == "1" for key, value in (line.split("=") for line in out.split())}


GENERATORS = {
    "columns": gen_columns,
    "paragraphs": gen_paragraphs,
    "hyphenation": gen_hyphenation,
    "ligatures": gen_ligatures,
    "whitespace": gen_whitespace,
    "rotated": gen_rotated,
    "empty": gen_empty,
    "nonlatin": gen_nonlatin,
    "special_chars": gen_special_chars,
    "edges": gen_edges,
    "annots": gen_annots,
    "styles": gen_styles,
    "vertical": gen_vertical,
    "cjk_not_embedded": gen_cjk_not_embedded,
    "rich_text_no_appearance": gen_rich_text_no_appearance,
    "long_document": gen_long_document,
}


def gen_reflow_html():
    body = "".join(
        f"<h2>Chapter {i}</h2><p>{LOREM * 2}</p><p><b>Bold</b>, <i>italic</i> and <code>monospaced</code> text. {PANGRAMS}</p>"
        "<ul><li>first item</li><li>second item, long enough to wrap around the end of the line in the default layout</li></ul>"
        for i in (1, 2)
    )
    table = "<table><tr><td>cell a1</td><td>cell b1</td></tr><tr><td>cell a2</td><td>cell b2</td></tr></table>"
    return f"<html><head><title>Reflowable HTML</title></head><body><h1>Reflowable HTML</h1>{body}{table}<p>x<sup>2</sup> and H<sub>2</sub>O.</p></body></html>".encode()


def gen_reflow_epub():
    import io
    import zipfile

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        def add(name, data, stored=False):
            info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED if stored else zipfile.ZIP_DEFLATED
            z.writestr(info, data)

        add("mimetype", "application/epub+zip", stored=True)
        add("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        add("content.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Reflowable EPUB</dc:title><dc:language>en</dc:language><dc:identifier id="id">zig-mupdf-reflow</dc:identifier></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>')
        for n in (1, 2):
            add(f"c{n}.xhtml", f'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>Part {n}</title></head><body><h1>Part {n}</h1><p>{LOREM * 3}</p><p style="text-align:justify">{PANGRAMS * 2}</p></body></html>')
    return buf.getvalue()


def gen_reflow_fb2():
    paragraphs = "".join(f"<p>{LOREM}{PANGRAMS}</p>" for _ in range(3))
    return (
        '<?xml version="1.0" encoding="utf-8"?><FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">'
        "<description><title-info><book-title>Reflowable FB2</book-title></title-info></description>"
        f"<body><section><title><p>Chapter</p></title>{paragraphs}</section></body></FictionBook>"
    ).encode()


def gen_reflow_txt():
    return (("A plain text file. " + LOREM + "\n\n" + PANGRAMS + "\n") * 3).encode()


REFLOW_GENERATORS = {
    "wrapped.html": gen_reflow_html,
    "wrapped.epub": gen_reflow_epub,
    "wrapped.fb2": gen_reflow_fb2,
    "wrapped.txt": gen_reflow_txt,
}


def generate(out_dir):
    os.makedirs(out_dir, exist_ok=True)
    paths = []
    for name, gen in GENERATORS.items():
        data = gen()
        if data is None:
            continue
        path = os.path.join(out_dir, name + ".pdf")
        with open(path, "wb") as f:
            f.write(data)
        paths.append(path)
    return paths


# ----------------------------------------------------------------------------
# Reference output and comparison
# ----------------------------------------------------------------------------


def reference(path, variant):
    """PyMuPDF's text per page: a list of bytes (None for a page that fails),
    or None if the document cannot be opened."""
    flags = VARIANTS[variant]
    try:
        doc = pymupdf.open(path)
        if doc.needs_pass and not doc.authenticate(PASSWORDS.get(os.path.basename(path), "")):
            return None
        count = doc.page_count
    except Exception:
        return None
    pages = []
    for n in range(count):
        try:
            page = doc[n]
            text = page.get_text("text") if flags is None else page.get_text("text", flags=flags)
            pages.append(text.encode("utf-8"))
        except Exception:
            pages.append(None)
    doc.close()
    return pages


def zig_output(paths, variant, dump_bin):
    """zig-mupdf's text per page, in the same shape as `reference`."""
    with tempfile.TemporaryDirectory() as tmp:
        result = {}
        # One run per directory of inputs keeps base names unique.
        by_dir = {}
        for path in paths:
            by_dir.setdefault(os.path.dirname(path), []).append(path)
        for i, group in enumerate(by_dir.values()):
            out = os.path.join(tmp, str(i))
            by_password = {}
            for path in group:
                by_password.setdefault(PASSWORDS.get(os.path.basename(path), ""), []).append(path)
            for password, files in by_password.items():
                for start in range(0, len(files), 200):
                    cmd = [dump_bin, out, f"--mode={variant}", f"--password={password}"] + files[start : start + 200]
                    proc = subprocess.run(cmd, capture_output=True)
                    if proc.returncode != 0:
                        sys.exit(f"{' '.join(cmd[:3])} ... failed ({proc.returncode}):\n{proc.stderr.decode(errors='replace')[-2000:]}")
            for path in group:
                name = os.path.basename(path)
                if os.path.exists(os.path.join(out, name + ".open_error")):
                    result[path] = None
                    continue
                pages = []
                while True:
                    base = os.path.join(out, f"{name}.p{len(pages)}")
                    if os.path.exists(base + ".txt"):
                        with open(base + ".txt", "rb") as f:
                            pages.append(f.read())
                    elif os.path.exists(base + ".error"):
                        pages.append(None)
                    else:
                        break
                result[path] = pages
        return result


def collect(args):
    paths = []
    for arg in args:
        if os.path.isdir(arg):
            paths += sorted(os.path.join(arg, f) for f in os.listdir(arg) if f.lower().endswith(".pdf"))
        else:
            paths.append(arg)
    return paths


def default_inputs(features):
    fixtures = os.path.join(ROOT, "tests", "fixtures")
    paths = collect([fixtures, os.path.join(ROOT, "examples", "example.pdf"), GOLDEN_DIR])
    if features["html"]:
        paths += sorted(os.path.join(REFLOW_DIR, name) for name in REFLOW_GENERATORS)
    else:
        note("built without -Dhtml: the reflowable documents in tests/fixtures/pymupdf_text/reflowable are not compared")
    return paths


def describe(pages):
    if pages is None:
        return "cannot open"
    return f"{len(pages)} pages"


def check(paths, dump_bin, verbose):
    if not os.path.exists(dump_bin):
        sys.exit(f"{dump_bin} not found: run `zig build -Doptimize=ReleaseFast` first")
    features = build_features(dump_bin)
    paths = paths or default_inputs(features)
    print(f"PyMuPDF {pymupdf.VersionBind}, MuPDF {pymupdf.mupdf_version}; {len(paths)} documents; zig-mupdf built with " + ", ".join(f"{k}={'on' if v else 'off'}" for k, v in features.items()))
    failures = 0
    totals = {v: [0, 0] for v in VARIANTS}
    rows = []
    notes = []
    zig = {variant: zig_output(paths, variant, dump_bin) for variant in VARIANTS}
    for path in paths:
        name = os.path.relpath(path, ROOT) if path.startswith(ROOT) else path
        option, known = KNOWN_DIFFERENCES.get(os.path.basename(path), (None, None)) if os.path.dirname(path) == GOLDEN_DIR else (None, None)
        if option and features[option]:
            known = None  # built with the option: must match like any other
        cells = []
        differs = False
        for variant in VARIANTS:
            want = reference(path, variant)
            got = zig[variant][path]
            if not want and not got:
                # No page to extract on either side. PyMuPDF refuses to open
                # a document with an invalid page count, zig-mupdf opens it
                # with zero pages.
                cells.append("no pages" if want == got else "no pages*")
                if want != got and variant == "default":
                    notes.append(f"* {name}: PyMuPDF: {describe(want)}, zig-mupdf: {describe(got)}")
                continue
            if want is None or got is None:
                cells.append(f"MISMATCH (PyMuPDF: {describe(want)}, zig: {describe(got)})")
                failures += 1
                continue
            bad = [n for n in range(max(len(want), len(got))) if n >= len(want) or n >= len(got) or want[n] != got[n]]
            same = len(want) - len([n for n in bad if n < len(want)])
            totals[variant][0] += len(want)
            totals[variant][1] += same
            cells.append(f"{same}/{len(want)}" + (" DIFF" if bad and not known else ""))
            if bad:
                differs = True
                failures += not known
                if verbose:
                    for n in bad[:3]:
                        w = want[n] if n < len(want) else None
                        g = got[n] if n < len(got) else None
                        print(f"--- {name} page {n} [{variant}]\n  PyMuPDF: {w!r}\n  zig:     {g!r}", file=sys.stderr)
        if known:
            if differs:
                notes.append(f"known difference, {name}: {known}")
            else:
                failures += 1
                notes.append(f"FAIL {name} matches although {option} is off: update KNOWN_DIFFERENCES and the docs")
        rows.append((name, cells))
    width = max(len(r[0]) for r in rows)
    print(f"{'document':<{width}}  " + "  ".join(f"{v:<12}" for v in VARIANTS))
    for name, cells in rows:
        print(f"{name:<{width}}  " + "  ".join(f"{c:<12}" for c in cells))
    for variant, (pages, same) in totals.items():
        print(f"{variant}: {same}/{pages} pages byte-identical")
    for line in notes:
        print(line)
    return failures


def write_golden(path):
    text = {}
    for variant in VARIANTS:
        pages = reference(path, variant)
        assert pages is not None and None not in pages, path
        text[variant] = [p.decode("utf-8") for p in pages]
    # A variant page equal to the default page is stored as null.
    for variant in VARIANTS:
        if variant != "default":
            text[variant] = [None if page == base else page for page, base in zip(text[variant], text["default"])]
    json_path = path[:-4] + ".json" if path.endswith(".pdf") else path + ".json"
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump({"pymupdf": pymupdf.VersionBind, "mupdf": pymupdf.mupdf_version, "text": text}, f, ensure_ascii=True, indent=1)
        f.write("\n")
    print(f"{os.path.relpath(path, ROOT)}: {len(text['default'])} pages, {os.path.getsize(path)} bytes")


def golden():
    os.makedirs(REFLOW_DIR, exist_ok=True)
    for folder in (GOLDEN_DIR, REFLOW_DIR):
        for name in os.listdir(folder):
            if os.path.isfile(os.path.join(folder, name)) and not name.startswith("."):
                os.remove(os.path.join(folder, name))
    for path in generate(GOLDEN_DIR):
        write_golden(path)
    for name, gen in REFLOW_GENERATORS.items():
        path = os.path.join(REFLOW_DIR, name)
        with open(path, "wb") as f:
            f.write(gen())
        write_golden(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("check", "generate", "golden"))
    parser.add_argument("paths", nargs="*")
    parser.add_argument("--dump-bin", default=DUMP_BIN)
    parser.add_argument("-v", "--verbose", action="store_true", help="print the differing pages")
    args = parser.parse_intermixed_args()
    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.mupdf_display_warnings(False)
    if args.command == "generate":
        if len(args.paths) != 1:
            parser.error("generate needs one output directory")
        for path in generate(args.paths[0]):
            print(path)
    elif args.command == "golden":
        golden()
    else:
        paths = collect(args.paths) if args.paths else None
        sys.exit(1 if check(paths, args.dump_bin, args.verbose) else 0)


if __name__ == "__main__":
    main()
