#!/usr/bin/env python3
"""Regenerate tests/fixtures/image_info.pdf (pure Python, no dependencies).

One page per case that `page.get_image_info()` / `Page.countImages()` must
agree on. Expected counts per page (PyMuPDF 2.2 / MuPDF 1.28.6):

  0  inline image (BI/ID/EI) + text                         1
  1  one image XObject drawn twice                          2
  2  form XObject drawing an image, form drawn twice,
     plus the image drawn directly                          3
  3  SMask image, /Mask stencil image, /ImageMask stencil,
     plus an image drawn at fill alpha 0.3 (skipped)        3
  4  /Rotate 90 page with one image                         1
  5  text only, no images                                   0
  6  axial shading via `sh` + a filled path                 1
  7  stamp annotation whose appearance draws an image       1
  8  /Rotate 270, CropBox offset, inline image identical
     to the XObject's pixels, plus that XObject             2
  9  nested forms (form in form) each drawing the image     2

Usage: python3 scripts/make_image_info_fixture.py [out.pdf]
"""
import sys
import zlib

class Pdf:
    def __init__(self):
        self.objs = []

    def reserve(self):
        self.objs.append(None)
        return len(self.objs)

    def set(self, num, body):
        self.objs[num - 1] = body

    def add(self, body):
        self.objs.append(body)
        return len(self.objs)

    def stream(self, dict_body, data, num=None):
        if isinstance(data, str):
            data = data.encode("latin-1")
        body = b"<< " + dict_body.encode() + b" /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"
        if num is None:
            return self.add(body)
        self.set(num, body)
        return num

    def write(self, path, root):
        out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        offsets = []
        for i, body in enumerate(self.objs, 1):
            if isinstance(body, str):
                body = body.encode()
            offsets.append(len(out))
            out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
        xref = len(out)
        out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(self.objs) + 1)
        for off in offsets:
            out += b"%010d 00000 n \n" % off
        out += b"trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(self.objs) + 1, root, xref)
        with open(path, "wb") as f:
            f.write(out)


def rgb_bytes(w, h):
    data = bytearray()
    for y in range(h):
        for x in range(w):
            data += bytes(((x * 37) % 256, (y * 53) % 256, ((x + y) * 29) % 256))
    return bytes(data)


def build(out):
    pdf = Pdf()
    catalog = pdf.reserve()
    pages = pdf.reserve()

    font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    PIX = rgb_bytes(8, 8)
    im1 = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceRGB "
                     "/BitsPerComponent 8 /Filter /FlateDecode", zlib.compress(PIX))

    smask = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray "
                       "/BitsPerComponent 8 /Filter /FlateDecode", zlib.compress(bytes(range(0, 256, 4))))
    im_smask = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceRGB "
                          "/BitsPerComponent 8 /Filter /FlateDecode /SMask %d 0 R" % smask,
                          zlib.compress(rgb_bytes(8, 8)[::-1]))
    # 8x8 1-bit stencil: one byte per row.
    stencil_bits = bytes([0xF0, 0x0F, 0xF0, 0x0F, 0xAA, 0x55, 0xAA, 0x55])
    mask = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ImageMask true", stencil_bits)
    im_mask = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray "
                         "/BitsPerComponent 8 /Mask %d 0 R" % mask, bytes(range(64)))
    im_stencil = pdf.stream("/Type /XObject /Subtype /Image /Width 8 /Height 8 /ImageMask true "
                            "/Decode [1 0]", stencil_bits)

    form1 = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] "
                       "/Resources << /XObject << /Im1 %d 0 R >> >>" % im1, "q 1 0 0 1 0 0 cm /Im1 Do Q")
    form_inner = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] "
                            "/Resources << /XObject << /Im1 %d 0 R >> >>" % im1, "/Im1 Do")
    form_outer = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] "
                            "/Resources << /XObject << /Im1 %d 0 R /Fi %d 0 R >> >>" % (im1, form_inner),
                            "q 0.5 0 0 0.5 0 0 cm /Im1 Do Q q 0.5 0 0 0.5 0.5 0.5 cm /Fi Do Q")

    gs_low = pdf.add("<< /Type /ExtGState /ca 0.3 /CA 0.3 >>")
    shading = pdf.add("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 200 0] "
                      "/Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> "
                      "/Extend [true true] >>")

    stamp_ap = pdf.stream("/Type /XObject /Subtype /Form /BBox [0 0 100 50] "
                          "/Resources << /XObject << /Im1 %d 0 R >> >>" % im1, "q 100 0 0 50 0 0 cm /Im1 Do Q")

    inline_hex = PIX.hex().upper()


    def page(content, resources="", extra=""):
        contents = pdf.stream("", content)
        return pdf.add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 300 400] /Contents %d 0 R "
                       "/Resources << /Font << /F1 %d 0 R >> %s >> %s >>" % (pages, contents, font, resources, extra))


    kids = []
    text = "BT /F1 12 Tf 20 370 Td (%s) Tj ET\n"

    # 0: inline image
    kids.append(page(text % "inline image" +
                     "q 80 0 0 60 50 200 cm BI /W 8 /H 8 /CS /RGB /BPC 8 /F /AHx ID\n" + inline_hex + ">\nEI Q"))
    # 1: same image twice
    kids.append(page(text % "same image twice" +
                     "q 50 0 0 50 20 20 cm /Im1 Do Q q 100 0 0 40 150 250 cm /Im1 Do Q",
                     "/XObject << /Im1 %d 0 R >>" % im1))
    # 2: form XObject drawn twice + direct image
    kids.append(page(text % "form xobject" +
                     "q 60 0 0 60 20 20 cm /Fm1 Do Q q 60 0 0 60 120 120 cm /Fm1 Do Q q 30 0 0 30 200 300 cm /Im1 Do Q",
                     "/XObject << /Fm1 %d 0 R /Im1 %d 0 R >>" % (form1, im1)))
    # 3: masks + a low-alpha draw
    kids.append(page(text % "masked images" +
                     "q 60 0 0 60 20 20 cm /Ims Do Q q 60 0 0 60 100 20 cm /Imm Do Q "
                     "q 0 0 1 rg 60 0 0 60 180 20 cm /Imst Do Q "
                     "q /GSlow gs 60 0 0 60 20 200 cm /Im1 Do Q",
                     "/XObject << /Ims %d 0 R /Imm %d 0 R /Imst %d 0 R /Im1 %d 0 R >> /ExtGState << /GSlow %d 0 R >>"
                     % (im_smask, im_mask, im_stencil, im1, gs_low)))
    # 4: rotated 90
    kids.append(page(text % "rotate 90" + "q 120 0 0 50 30 60 cm /Im1 Do Q",
                     "/XObject << /Im1 %d 0 R >>" % im1, "/Rotate 90"))
    # 5: no images
    kids.append(page(text % "no images here" + "0 0 1 RG 20 20 100 100 re S"))
    # 6: shading
    kids.append(page(text % "shading" + "q 20 20 200 100 re W n /Sh1 sh Q 1 0 0 rg 20 200 50 50 re f",
                     "/Shading << /Sh1 %d 0 R >>" % shading))
    # 7: stamp annotation with an image appearance
    annot = pdf.add("<< /Type /Annot /Subtype /Stamp /Rect [50 50 150 100] /F 4 /AP << /N %d 0 R >> >>" % stamp_ap)
    kids.append(page(text % "annotation image", "", "/Annots [%d 0 R]" % annot))
    # 8: rotated 270 with a CropBox offset, inline copy of Im1 + Im1
    kids.append(page(text % "rotate 270 cropbox" +
                     "q 40 0 0 40 60 80 cm BI /W 8 /H 8 /CS /RGB /BPC 8 /F /AHx ID\n" + inline_hex + ">\nEI Q "
                     "q 70 0 0 30 100 200 cm /Im1 Do Q",
                     "/XObject << /Im1 %d 0 R >>" % im1, "/Rotate 270 /CropBox [10 20 290 380]"))
    # 9: nested forms
    kids.append(page(text % "nested forms" + "q 100 0 0 100 50 50 cm /Fo Do Q",
                     "/XObject << /Fo %d 0 R >>" % form_outer))

    pdf.set(pages, "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join("%d 0 R" % k for k in kids), len(kids)))
    pdf.set(catalog, "<< /Type /Catalog /Pages %d 0 R >>" % pages)
    pdf.write(out, catalog)
    print("wrote", out, len(kids), "pages")


if __name__ == "__main__":
    build(sys.argv[1] if len(sys.argv) > 1 else "tests/fixtures/image_info.pdf")
