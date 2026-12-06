#!/usr/bin/env python3
"""Generate PDFs that exercise image listing and extraction.

Writes the files into the directory given as the first argument (default
zig-out/image-corpus). Used by scripts/image_parity.py; the small
`images_mixed.pdf` is also checked in as tests/fixtures/images_mixed.pdf.

Needs Pillow (with JPEG 2000 and libtiff support, as in the PyPI wheels).
"""
import io
import os
import sys
import zlib

from PIL import Image, ImageCms


# ---------------------------------------------------------------------------
# Minimal PDF writer
# ---------------------------------------------------------------------------
class Pdf:
    def __init__(self):
        self.objs = []  # bytes bodies, object number = index + 1
        self.pages = []

    def reserve(self):
        self.objs.append(None)
        return len(self.objs)

    def set(self, num, body):
        self.objs[num - 1] = body if isinstance(body, bytes) else body.encode("latin-1")

    def add(self, body):
        num = self.reserve()
        self.set(num, body)
        return num

    def stream(self, dict_body, data, num=None):
        if num is None:
            num = self.reserve()
        head = f"<<{dict_body}/Length {len(data)}>>\nstream\n".encode("latin-1")
        self.set(num, head + data + b"\nendstream")
        return num

    def page(self, resources, content, size=(200, 200)):
        """resources: PDF dict text for /Resources; content: bytes."""
        c = self.stream("", content)
        self.pages.append((resources, c, size))

    def bytes(self):
        pages_num = self.reserve()
        kids = []
        for resources, c, (w, h) in self.pages:
            kids.append(self.add(
                f"<</Type/Page/Parent {pages_num} 0 R/MediaBox[0 0 {w} {h}]"
                f"/Resources {resources}/Contents {c} 0 R>>"))
        self.set(pages_num, f"<</Type/Pages/Count {len(kids)}/Kids[{' '.join(f'{k} 0 R' for k in kids)}]>>")
        catalog = self.add(f"<</Type/Catalog/Pages {pages_num} 0 R>>")
        out = io.BytesIO()
        out.write(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        offsets = []
        for i, body in enumerate(self.objs):
            offsets.append(out.tell())
            out.write(f"{i + 1} 0 obj\n".encode() + body + b"\nendobj\n")
        xref = out.tell()
        out.write(f"xref\n0 {len(self.objs) + 1}\n0000000000 65535 f \n".encode())
        for off in offsets:
            out.write(f"{off:010d} 00000 n \n".encode())
        out.write(f"trailer\n<</Size {len(self.objs) + 1}/Root {catalog} 0 R>>\nstartxref\n{xref}\n%%EOF\n".encode())
        return out.getvalue()


def draw(names, size=100):
    """Content stream painting each named XObject in its own cell."""
    ops = []
    for i, n in enumerate(names):
        x, y = (i % 10) * 20, (i // 10) * 20 % 200
        ops.append(f"q {size / 10:.1f} 0 0 {size / 10:.1f} {x} {y} cm /{n} Do Q")
    return "\n".join(ops).encode()


def xobjects(mapping):
    return "<<" + "".join(f"/{k} {v} 0 R" for k, v in mapping.items()) + ">>"


# ---------------------------------------------------------------------------
# Pixel sources and encoders
# ---------------------------------------------------------------------------
def gradient(w, h, mode="RGB", seed=0):
    img = Image.new("RGB", (w, h))
    px = img.load()
    for y in range(h):
        for x in range(w):
            px[x, y] = ((x * 255 // max(w - 1, 1) + seed) % 256,
                        (y * 255 // max(h - 1, 1) + 3 * seed) % 256,
                        ((x ^ y) * 7 + seed) % 256)
    return img.convert(mode)


def encode(img, fmt, **kw):
    buf = io.BytesIO()
    img.save(buf, fmt, **kw)
    return buf.getvalue()


def image_xobj(pdf, w, h, cs, bpc, data, filt=None, extra=""):
    f = f"/Filter{filt}" if filt else ""
    cs_part = f"/ColorSpace {cs}" if cs else ""
    bpc_part = f"/BitsPerComponent {bpc}" if bpc else ""
    return pdf.stream(f"/Type/XObject/Subtype/Image/Width {w}/Height {h}{cs_part}{bpc_part}{f}{extra}", data)


def flate_image(pdf, img, extra=""):
    cs = {"RGB": "/DeviceRGB", "L": "/DeviceGray", "CMYK": "/DeviceCMYK"}[img.mode]
    return image_xobj(pdf, img.width, img.height, cs, 8, zlib.compress(img.tobytes()), "/FlateDecode", extra)


def jpeg_image(pdf, img, extra="", **kw):
    cs = {"RGB": "/DeviceRGB", "L": "/DeviceGray", "CMYK": "/DeviceCMYK"}[img.mode]
    return image_xobj(pdf, img.width, img.height, cs, 8, encode(img, "JPEG", quality=85, **kw), "/DCTDecode", extra)


def rle_encode(data):
    out = bytearray()
    for i in range(0, len(data), 128):
        chunk = data[i:i + 128]
        out.append(len(chunk) - 1)
        out += chunk
    out.append(128)
    return bytes(out)


def lzw_encode(data):
    """PDF LZWDecode (EarlyChange 1) encoder."""
    out, bits, nbits = bytearray(), 0, 0
    width = 9

    def emit(code):
        nonlocal bits, nbits
        bits = (bits << width) | code
        nbits += width
        while nbits >= 8:
            nbits -= 8
            out.append((bits >> nbits) & 0xFF)

    table = {bytes([i]): i for i in range(256)}
    next_code = 258
    emit(256)
    w = b""
    for b in data:
        wc = w + bytes([b])
        if wc in table:
            w = wc
            continue
        emit(table[w])
        table[wc] = next_code
        next_code += 1
        if next_code + 1 >= (1 << width) and width < 12:
            width += 1
        if next_code >= 4094:
            emit(256)
            table = {bytes([i]): i for i in range(256)}
            next_code, width = 258, 9
        w = bytes([b])
    if w:
        emit(table[w])
    emit(257)
    if nbits:
        out.append((bits << (8 - nbits)) & 0xFF)
    return bytes(out)


def ccitt_g4(img):
    """Raw CCITT G4 data for a 1-bit image, via a single-strip TIFF."""
    tif = encode(img.convert("1"), "TIFF", compression="group4")
    t = Image.open(io.BytesIO(tif))
    off, cnt = t.tag_v2[273][0], t.tag_v2[279][0]
    return tif[off:off + cnt]


def srgb_icc():
    return ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()


# ---------------------------------------------------------------------------
# Corpus files
# ---------------------------------------------------------------------------
def mixed():
    """One of each common kind; checked in as tests/fixtures/images_mixed.pdf."""
    pdf = Pdf()
    rgb = gradient(16, 12)
    jpeg = jpeg_image(pdf, rgb)                                  # passthrough
    gray_jpeg = jpeg_image(pdf, gradient(8, 8, "L", 5))          # passthrough
    cmyk_jpeg = jpeg_image(pdf, gradient(10, 6, "CMYK", 9))      # re-encoded JPEG
    flate = flate_image(pdf, gradient(9, 7, seed=20))            # -> PNG
    smask = flate_image(pdf, gradient(9, 7, "L", 40))
    with_smask = flate_image(pdf, gradient(9, 7, seed=60), f"/SMask {smask} 0 R")
    jpx = image_xobj(pdf, 12, 10, None, None,
                     encode(gradient(12, 10, seed=80), "JPEG2000", no_jp2=True), "/JPXDecode")
    # Form XObject that reuses the JPEG and adds its own image.
    form_img = flate_image(pdf, gradient(4, 4, "L", 100))
    form = pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 10 10]"
                      f"/Resources<</XObject{xobjects({'FImg': form_img, 'FJpeg': jpeg})}>>",
                      b"q 10 0 0 10 0 0 cm /FImg Do /FJpeg Do Q")
    inline = b"q 20 0 0 20 150 150 cm BI /W 2 /H 2 /CS /G /BPC 8 ID \x00\x80\x80\xff EI Q\n"
    names = {"Im1": jpeg, "Im2": gray_jpeg, "Im3": cmyk_jpeg, "Im4": flate,
             "Im5": with_smask, "Im6": jpx, "Im7": jpeg, "Fm1": form}
    pdf.page(f"<</XObject{xobjects(names)}>>", draw(names) + b"\n" + inline)
    # Second page: same image again plus an inline-only page body.
    pdf.page(f"<</XObject{xobjects({'X': jpeg})}>>", draw(["X"]) + b"\n" + inline)
    return pdf.bytes()


def many():
    """More than 256 images on one page; also one image under 300 names."""
    pdf = Pdf()
    distinct = {f"I{i}": flate_image(pdf, gradient(2, 2, "L", i)) for i in range(300)}
    pdf.page(f"<</XObject{xobjects(distinct)}>>", draw(distinct))
    shared = jpeg_image(pdf, gradient(8, 8))
    same = {f"S{i}": shared for i in range(300)}
    pdf.page(f"<</XObject{xobjects(same)}>>", draw(same))
    return pdf.bytes()


def colorspaces():
    pdf = Pdf()
    img = gradient(8, 6, seed=3)
    icc = pdf.stream("/N 3/Alternate/DeviceRGB", srgb_icc())
    ims = {}
    ims["Icc"] = image_xobj(pdf, 8, 6, f"[/ICCBased {icc} 0 R]", 8, zlib.compress(img.tobytes()), "/FlateDecode")
    ims["IccJpeg"] = image_xobj(pdf, 8, 6, f"[/ICCBased {icc} 0 R]", 8, encode(img, "JPEG"), "/DCTDecode")
    pal = img.convert("P", palette=Image.ADAPTIVE, colors=16)
    lut = bytes(pal.getpalette()[:48])
    ims["Indexed"] = image_xobj(pdf, 8, 6, f"[/Indexed/DeviceRGB 15 <{lut.hex()}>]", 8,
                                zlib.compress(pal.tobytes()), "/FlateDecode")
    fn = pdf.add("<</FunctionType 2/Domain[0 1]/C0[0 0 0 0]/C1[1 0 0 0]/N 1>>")
    ims["Sep"] = image_xobj(pdf, 8, 6, f"[/Separation/Spot/DeviceCMYK {fn} 0 R]", 8,
                            zlib.compress(img.convert("L").tobytes()), "/FlateDecode")
    fn2 = pdf.stream("/FunctionType 4/Domain[0 1 0 1]/Range[0 1 0 1 0 1]", b"{0}")
    ims["DevN"] = image_xobj(pdf, 8, 6, f"[/DeviceN[/A/B][/ICCBased {icc} 0 R] {fn2} 0 R]", 8,
                             zlib.compress(bytes(8 * 6 * 2)), "/FlateDecode")
    ims["Cal"] = image_xobj(pdf, 8, 6, "[/CalRGB<</WhitePoint[0.9505 1 1.089]>>]", 8,
                            zlib.compress(img.tobytes()), "/FlateDecode")
    ims["Gray16"] = image_xobj(pdf, 4, 4, "/DeviceGray", 16, zlib.compress(bytes(range(32))), "/FlateDecode")
    ims["Gray1"] = image_xobj(pdf, 8, 2, "/DeviceGray", 1, b"\xaa\x55", None)
    ims["Gray4"] = image_xobj(pdf, 4, 2, "/DeviceGray", 4, b"\x01\x23\x45\x67", None)
    ims["Mask"] = image_xobj(pdf, 8, 2, None, None, b"\xf0\x0f", None, "/ImageMask true")
    ims["MaskDecode"] = image_xobj(pdf, 8, 2, None, 1, b"\xf0\x0f", None, "/ImageMask true/Decode[1 0]")
    ims["Cmyk"] = flate_image(pdf, gradient(5, 5, "CMYK", 11))
    ims["CmykInvJpeg"] = jpeg_image(pdf, gradient(10, 6, "CMYK", 12), "/Decode[1 0 1 0 1 0 1 0]")
    ims["Decode"] = flate_image(pdf, gradient(5, 5, seed=13), "/Decode[1 0 1 0 1 0]")
    ims["ColorKey"] = flate_image(pdf, gradient(5, 5, seed=14), "/Mask[0 10 0 10 0 10]")
    stencil = image_xobj(pdf, 5, 5, None, None, b"\xf8\x88\x88\x88\xf8", None, "/ImageMask true")
    ims["StencilMasked"] = flate_image(pdf, gradient(5, 5, seed=15), f"/Mask {stencil} 0 R")
    jsmask = jpeg_image(pdf, gradient(6, 6, "L", 16))
    ims["JpegSMask"] = jpeg_image(pdf, gradient(6, 6, seed=17), f"/SMask {jsmask} 0 R")
    ims["JpxSMaskInData"] = image_xobj(pdf, 6, 6, None, None,
                                       encode(gradient(6, 6, "RGB", 18).convert("RGBA"), "JPEG2000"),
                                       "/JPXDecode", "/SMaskInData 1")
    ims["JpxGray"] = image_xobj(pdf, 6, 6, "/DeviceGray", 8,
                                encode(gradient(6, 6, "L", 19), "JPEG2000", no_jp2=True), "/JPXDecode")
    pdf.page(f"<</XObject{xobjects(ims)}>>", draw(ims))
    return pdf.bytes()


def filters():
    pdf = Pdf()
    img = gradient(7, 5, seed=21)
    raw = img.tobytes()
    ims = {}
    ims["Raw"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, raw)
    ims["Hex"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, raw.hex().encode() + b">", "/ASCIIHexDecode")
    ims["Rle"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, rle_encode(raw), "/RunLengthDecode")
    ims["Lzw"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, lzw_encode(raw), "/LZWDecode")
    ims["FlateArr"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, zlib.compress(raw), "[/FlateDecode]")
    ims["HexDct"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, encode(img, "JPEG").hex().encode() + b">",
                               "[/ASCIIHexDecode/DCTDecode]")
    ims["DctArr"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, encode(img, "JPEG"), "[/DCTDecode]")
    ims["FlateDct"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, zlib.compress(encode(img, "JPEG")),
                                 "[/FlateDecode/DCTDecode]")
    ims["Progressive"] = image_xobj(pdf, 32, 32, "/DeviceRGB", 8,
                                    encode(gradient(32, 32, seed=22), "JPEG", progressive=True), "/DCTDecode")
    # PNG predictor (what PNG -> PDF converters write).
    rows = b"".join(b"\x00" + raw[y * 21:(y + 1) * 21] for y in range(5))
    ims["Predictor"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, zlib.compress(rows), "/FlateDecode",
                                  "/DecodeParms<</Predictor 15/Colors 3/Columns 7>>")
    bw = gradient(40, 20, "L", 23).point(lambda v: 255 if v > 128 else 0)
    ims["Fax"] = image_xobj(pdf, 40, 20, "/DeviceGray", 1, ccitt_g4(bw), "/CCITTFaxDecode",
                            "/DecodeParms<</K -1/Columns 40/Rows 20/BlackIs1 false>>")
    ims["Abbrev"] = image_xobj(pdf, 7, 5, "/RGB", 8, zlib.compress(raw), "/Fl", "")
    # Abbreviated keys as used by inline images.
    ims["AbbrevKeys"] = pdf.stream(f"/Type/XObject/Subtype/Image/W 7/H 5/CS/DeviceRGB/BPC 8/F/FlateDecode",
                                   zlib.compress(raw))
    # Indirect /Width.
    w = pdf.add("7")
    ims["IndirectW"] = pdf.stream(f"/Type/XObject/Subtype/Image/Width {w} 0 R/Height 5/ColorSpace/DeviceRGB"
                                  "/BitsPerComponent 8/Filter/FlateDecode", zlib.compress(raw))
    # Broken image data.
    ims["BadFlate"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, b"not flate data", "/FlateDecode")
    ims["BadJpeg"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, b"\xff\xd8garbage", "/DCTDecode")
    ims["Truncated"] = image_xobj(pdf, 7, 5, "/DeviceRGB", 8, raw[:20])
    pdf.page(f"<</XObject{xobjects(ims)}>>", draw(ims))
    return pdf.bytes()


def structure():
    """Forms, nesting, sharing, cycles, inherited resources, non-image entries."""
    pdf = Pdf()
    a = jpeg_image(pdf, gradient(6, 6, seed=31))
    b = flate_image(pdf, gradient(6, 6, seed=32))
    c = flate_image(pdf, gradient(6, 6, seed=33))
    inner = pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 1 1]/Resources<</XObject{xobjects({'C': c, 'A': a})}>>",
                       b"/C Do /A Do")
    outer = pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 1 1]/Resources<</XObject{xobjects({'B': b, 'In': inner})}>>",
                       b"/B Do /In Do")
    # Form whose /Resources is shared with the page (same object).
    shared_res, self_form = pdf.reserve(), pdf.reserve()
    pdf.set(shared_res, f"<</XObject<</A {a} 0 R/Self {self_form} 0 R>>>>")
    pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 1 1]/Resources {shared_res} 0 R", b"/A Do", num=self_form)
    # Cycle between two forms.
    f1, f2 = pdf.reserve(), pdf.reserve()
    pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 1 1]/Resources<</XObject<</G {f2} 0 R/B {b} 0 R>>>>", b"/G Do", num=f1)
    pdf.stream(f"/Type/XObject/Subtype/Form/BBox[0 0 1 1]/Resources<</XObject<</H {f1} 0 R/C {c} 0 R>>>>", b"/H Do", num=f2)
    not_image = pdf.add("<</Foo 1>>")
    number = pdf.add("42")

    # Page 1: outer form twice (second visit hits PyMuPDF's tracer), plus siblings after it.
    pdf.page(f"<</XObject{xobjects({'O1': outer, 'O2': outer, 'Z': c})}>>", b"/O1 Do /O2 Do /Z Do")
    # Page 2: shared resources object (circular /Resources).
    pdf.page(f"{shared_res} 0 R", b"/Self Do /A Do")
    # Page 3: cycle between forms.
    pdf.page(f"<</XObject{xobjects({'F': f1, 'A': a})}>>", b"/F Do")
    # Page 4: junk entries in /XObject, direct (non-indirect) image dictionary.
    pdf.page(f"<</XObject<</N {not_image} 0 R/Num {number} 0 R/Null null/Missing 9999 0 R"
             f"/Direct<</Type/XObject/Subtype/Image/Width 1/Height 1/ColorSpace/DeviceGray/BitsPerComponent 8>>"
             f"/A {a} 0 R>>>>", b"/A Do")
    # Page 5: no resources at all; Page 6: XObject is not a dict.
    pdf.page("<<>>", b"")
    pdf.page("<</XObject 5>>", b"")
    return pdf.bytes()


def inherited():
    pdf = Pdf()
    a = jpeg_image(pdf, gradient(6, 6, seed=41))
    content = pdf.stream("", b"/A Do")
    pages = pdf.reserve()
    page = pdf.add(f"<</Type/Page/Parent {pages} 0 R/MediaBox[0 0 100 100]/Contents {content} 0 R>>")
    pdf.set(pages, f"<</Type/Pages/Count 1/Kids[{page} 0 R]/Resources<</XObject<</A {a} 0 R>>>>>>")
    cat = pdf.add(f"<</Type/Catalog/Pages {pages} 0 R>>")
    # Write by hand: the writer's bytes() would add its own page tree.
    outbuf = io.BytesIO()
    outbuf.write(b"%PDF-1.7\n")
    offs = []
    for i, body in enumerate(pdf.objs):
        offs.append(outbuf.tell())
        outbuf.write(f"{i + 1} 0 obj\n".encode() + body + b"\nendobj\n")
    x = outbuf.tell()
    outbuf.write(f"xref\n0 {len(pdf.objs) + 1}\n0000000000 65535 f \n".encode())
    for o in offs:
        outbuf.write(f"{o:010d} 00000 n \n".encode())
    outbuf.write(f"trailer\n<</Size {len(pdf.objs) + 1}/Root {cat} 0 R>>\nstartxref\n{x}\n%%EOF\n".encode())
    return outbuf.getvalue()


def larger():
    """Bigger photos, where re-encoding cost and stream copying matter."""
    pdf = Pdf()
    big = gradient(400, 300, seed=51)
    ims = {
        "Jpeg": jpeg_image(pdf, big),
        "Png": flate_image(pdf, big),
        "Cmyk": jpeg_image(pdf, big.convert("CMYK")),
        "Jpx": image_xobj(pdf, 400, 300, "/DeviceRGB", 8, encode(big, "JPEG2000"), "/JPXDecode"),
    }
    pdf.page(f"<</XObject{xobjects(ims)}>>", draw(ims), size=(600, 600))
    return pdf.bytes()


CORPUS = {
    "images_mixed.pdf": mixed,
    "images_many.pdf": many,
    "images_colorspaces.pdf": colorspaces,
    "images_filters.pdf": filters,
    "images_structure.pdf": structure,
    "images_inherited.pdf": inherited,
    "images_larger.pdf": larger,
}


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "zig-out/image-corpus"
    os.makedirs(out, exist_ok=True)
    for name, fn in CORPUS.items():
        with open(os.path.join(out, name), "wb") as f:
            f.write(fn())
        print(os.path.join(out, name))


if __name__ == "__main__":
    main()
