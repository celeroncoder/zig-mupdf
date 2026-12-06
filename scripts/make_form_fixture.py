#!/usr/bin/env python3
"""Regenerate tests/fixtures/form_sample.pdf (needs `pip install pymupdf`).

A one-page AcroForm with a text field, a length-limited text field, a
read-only text field, a checkbox, a combo box and a list box, used by the
form-filling tests in src/parity_test.zig.
"""
import pymupdf

doc = pymupdf.open()
page = doc.new_page(width=612, height=792)
page.insert_text((72, 60), "Form fixture", fontsize=14)


def add(name, kind, rect, **kw):
    w = pymupdf.Widget()
    w.field_name = name
    w.field_type = kind
    w.rect = pymupdf.Rect(rect)
    for k, v in kw.items():
        setattr(w, k, v)
    page.add_widget(w)


T = pymupdf.PDF_WIDGET_TYPE_TEXT
add("name", T, (72, 100, 300, 120), field_value="")
add("zip", T, (72, 130, 300, 150), field_value="", text_maxlen=5)
add("locked", T, (72, 160, 300, 180), field_value="fixed",
    field_flags=pymupdf.PDF_FIELD_IS_READ_ONLY)
add("subscribe", pymupdf.PDF_WIDGET_TYPE_CHECKBOX, (72, 190, 88, 206), field_value=False)
add("country", pymupdf.PDF_WIDGET_TYPE_COMBOBOX, (72, 220, 300, 240),
    choice_values=["Germany", "India", "Japan"], field_value="Germany")
add("colour", pymupdf.PDF_WIDGET_TYPE_LISTBOX, (72, 250, 300, 310),
    choice_values=["Red", "Green", "Blue"], field_value="Red")

doc.save("tests/fixtures/form_sample.pdf", garbage=3, deflate=True)
