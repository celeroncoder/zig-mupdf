/**
 * MuPDF shim, PyMuPDF-parity additions.
 *
 * Same contract as mupdf_shim.h: every function that can reach a throwing
 * MuPDF call wraps it in fz_try/fz_catch and reports failure through its
 * return value, so nothing longjmps across the Zig boundary.
 *
 * Kept in its own header/source pair so that feature work does not touch
 * the core shim.
 */

#ifndef MUPDF_SHIM_PARITY_H
#define MUPDF_SHIM_PARITY_H

#include "mupdf_shim.h"

/* ============================================
 * Structured text export
 * ============================================ */

#define MUPDF_SHIM_STEXT_HTML 0
#define MUPDF_SHIM_STEXT_XHTML 1
#define MUPDF_SHIM_STEXT_XML 2

/* Serialise a structured text page (the page fragment only, no document
 * header/trailer). `id` is the page number used in the element id.
 * Returns NULL on error. Caller drops the buffer. */
fz_buffer *mupdf_shim_stext_to_format(fz_context *ctx, fz_stext_page *text, int format, int id);

/* Build a structured text page from the page contents plus, unlike
 * fz_new_stext_page_from_page, its annotations and form widgets (this is what
 * PyMuPDF's get_text() extracts from). Returns NULL on error. */
fz_stext_page *mupdf_shim_new_stext_page_with_annots(fz_context *ctx, fz_page *page, const fz_stext_options *opts);

/* Like mupdf_shim_new_stext_page (annots == 0) or
 * mupdf_shim_new_stext_page_with_annots (annots != 0), but for a PDF page
 * with a /Rotate of 90, 180 or 270 the text page is built as if /Rotate were
 * 0. PyMuPDF does this for every get_text() call (it sets /Rotate to 0 while
 * it builds the text page), so its coordinates, clipping and line grouping
 * are those of the unrotated page. Unlike PyMuPDF this does not write to the
 * document: the page reads its attributes from a private copy of the page
 * dictionary for the duration of the run. Returns NULL on error. */
fz_stext_page *mupdf_shim_new_stext_page_unrotated(fz_context *ctx, fz_page *page, const fz_stext_options *opts, int annots);

/* Bounding box of a character as PyMuPDF computes it (its JM_char_bbox with
 * the default settings): the character quad, except that for fonts whose
 * ascender - descender is less than 1 the quad is rebuilt with a height of
 * one font size. PyMuPDF's plain text output keeps a character only if this
 * box overlaps the text page's mediabox. Never throws. */
fz_rect mupdf_shim_pymupdf_char_bbox(fz_context *ctx, const fz_stext_line *line, const fz_stext_char *ch);

/* Lay out a reflowable document (EPUB, HTML, FB2, ...) with the page size
 * and font size PyMuPDF applies when it opens one: 400 x 600 points, 11 point
 * text. MuPDF's own default is 420 x 595 at 12 points, which wraps lines
 * elsewhere. Does nothing for other documents (PDF, XPS, images, ...).
 * Returns 0 on success, -1 on error. */
int mupdf_shim_layout_like_pymupdf(fz_context *ctx, fz_document *doc);

/* Text inside a rectangle as a newly allocated, NUL-terminated UTF-8 string.
 * Returns NULL on error. Free with mupdf_shim_free. */
char *mupdf_shim_stext_copy_rect(fz_context *ctx, fz_stext_page *text, fz_rect area, int crlf);

/* Free memory handed out by a shim function. */
void mupdf_shim_free(fz_context *ctx, void *ptr);

/* Font name without needing a context ("" for a NULL font). */
const char *mupdf_shim_font_name_raw(fz_font *font);

/* Name of an image's colorspace ("" if it has none, e.g. an image mask). */
const char *mupdf_shim_image_colorspace_name(fz_context *ctx, fz_image *img);

/* Font ascender / descender (em units). Return 0 for a NULL font. */
float mupdf_shim_font_ascender(fz_context *ctx, fz_font *font);
float mupdf_shim_font_descender(fz_context *ctx, fz_font *font);

/* ============================================
 * Rendering
 * ============================================ */

/* Render a page with full control over the output pixmap.
 *   cs      target colorspace (NULL = alpha-only mask)
 *   alpha   non-zero for a transparent background
 *   clip    page-space rectangle to render, or NULL for the whole page
 *   annots  zero to draw page contents only (no annotations or widgets)
 * Returns NULL on error. */
fz_pixmap *mupdf_shim_render_page(fz_context *ctx, fz_page *page, fz_matrix ctm,
                                  fz_colorspace *cs, int alpha, const fz_rect *clip, int annots);

/* Convert a pixmap to another colorspace. Returns NULL on error. */
fz_pixmap *mupdf_shim_convert_pixmap(fz_context *ctx, fz_pixmap *pix, fz_colorspace *cs, int keep_alpha);

/* Encode a pixmap as JPEG (quality 1-100). Returns NULL on error
 * (JPEG cannot store alpha). Caller drops the buffer. */
fz_buffer *mupdf_shim_pixmap_to_jpeg(fz_context *ctx, fz_pixmap *pix, int quality);

/* Encode a pixmap as PNM/PAM. Returns NULL on error. Caller drops the buffer. */
fz_buffer *mupdf_shim_pixmap_to_pnm(fz_context *ctx, fz_pixmap *pix);

/* ============================================
 * Saving, encryption, permissions
 * ============================================ */

/* Write a PDF to memory. Returns NULL on error. Caller drops the buffer. */
fz_buffer *mupdf_shim_write_document(fz_context *ctx, pdf_document *doc, const pdf_write_options *opts);

/* Whether the document carries an /Encrypt dictionary (0/1). */
int mupdf_shim_document_is_encrypted(fz_context *ctx, pdf_document *doc);

/* Permission bits of the document (PDF_PERM_*). Returns 0 on success, -1 on error. */
int mupdf_shim_document_permissions(fz_context *ctx, pdf_document *doc, int *out);

/* Whether an incremental save is possible (0/1), -1 on error. */
int mupdf_shim_can_save_incrementally(fz_context *ctx, pdf_document *doc);

/* ============================================
 * Page tree editing
 * ============================================ */

/* Insert a blank page before index `at` (-1 or >= count appends).
 * Returns 0 on success, -1 on error. */
int mupdf_shim_new_page(fz_context *ctx, pdf_document *doc, int at, float width, float height, int rotate);

/* Copy pages [from, to] (inclusive; from > to copies in reverse order) of
 * `src` into `dst`, inserting before `start_at` (-1 appends). One graft map
 * is shared by the whole run so fonts/images used by several pages are
 * copied once.
 *   rotate       -1 keeps each page's rotation, otherwise 0/90/180/270
 *   copy_annots  non-zero also copies annotations and URI links
 *                (widgets, popups and internal links are skipped)
 * Returns the number of pages inserted, or -1 on error. */
int mupdf_shim_insert_pdf(fz_context *ctx, pdf_document *dst, pdf_document *src,
                          int from, int to, int start_at, int rotate, int copy_annots);

/* Set /Rotate on a page. Returns 0 on success, -1 on error. */
int mupdf_shim_set_page_rotation(fz_context *ctx, pdf_page *page, int rotate);

/* Duplicate page `from` before index `to` (-1 appends). The copy shares the
 * content streams and resources of the original; annotations are not copied.
 * Returns 0 on success, -1 on error. */
int mupdf_shim_copy_page(fz_context *ctx, pdf_document *doc, int from, int to);

/* Move page `from` so that it sits before the page currently at index `to`
 * (-1 moves it to the end). Returns 0 on success, -1 on error. */
int mupdf_shim_move_page(fz_context *ctx, pdf_document *doc, int from, int to);

/* ============================================
 * Outline (table of contents) writing
 * ============================================ */

/* Replace the document outline. Entry i has nesting level levels[i]
 * (1 = top level, may grow by at most one per step), title titles[i] (UTF-8)
 * and target page pages[i] (0-based, -1 for no destination).
 * n == 0 removes the outline. Returns 0 on success, -1 on error. */
int mupdf_shim_set_toc(fz_context *ctx, pdf_document *doc, int n,
                       const int *levels, const char *const *titles, const int *pages);

/* ============================================
 * Redaction
 * ============================================ */

/* Apply every redaction annotation on the page.
 * Returns 1 if content was removed, 0 if there was nothing to do, -1 on error. */
int mupdf_shim_apply_redactions(fz_context *ctx, pdf_page *page,
                                int black_boxes, int image_method, int line_art, int text);

/* ============================================
 * Form filling
 * ============================================ */

/* Whether the document has an AcroForm with fields (0/1). */
int mupdf_shim_is_form_pdf(fz_context *ctx, pdf_document *doc);

/* Fully qualified field name. Copies up to size-1 bytes plus NUL into buf
 * and returns the full length (like snprintf), or -1 on error. */
int mupdf_shim_widget_name(fz_context *ctx, pdf_annot *widget, char *buf, size_t size);

/* Field flags (/Ff). Returns 0 on error. */
int mupdf_shim_widget_field_flags(fz_context *ctx, pdf_annot *widget);

/* /MaxLen of a text field, 0 if unlimited. */
int mupdf_shim_widget_max_len(fz_context *ctx, pdf_annot *widget);

/* Set the value of a text field and regenerate its appearance.
 * Returns 1 if accepted, 0 if rejected, -1 on error. */
int mupdf_shim_widget_set_text_value(fz_context *ctx, pdf_annot *widget, const char *value);

/* Select one option of a combo box / list box.
 * Returns 1 if accepted, 0 if rejected, -1 on error. */
int mupdf_shim_widget_set_choice_value(fz_context *ctx, pdf_annot *widget, const char *value);

/* Number of options of a choice field; fills opts[0..max) with borrowed
 * strings (export values when exportval is non-zero). -1 on error. */
int mupdf_shim_widget_choice_options(fz_context *ctx, pdf_annot *widget, int exportval, const char **opts, int max);

/* Whether a checkbox / radio button is on (0/1), -1 on error. */
int mupdf_shim_widget_is_checked(fz_context *ctx, pdf_annot *widget);

/* Turn a checkbox / radio button on or off. Returns 0 on success, -1 on error
 * (including "not a checkbox or radio button"). */
int mupdf_shim_widget_set_checked(fz_context *ctx, pdf_annot *widget, int on);

/* Regenerate the widget appearance if needed. Returns 0 on success, -1 on error. */
int mupdf_shim_widget_update(fz_context *ctx, pdf_annot *widget);

#endif /* MUPDF_SHIM_PARITY_H */
