/**
 * MuPDF shim, PyMuPDF-parity additions (see mupdf_shim_parity.h).
 *
 * This file includes the real MuPDF headers, so it must not include the
 * shim headers (they replace mupdf/fitz/font.h with an opaque fz_font).
 * Constants shared with the header are repeated here and must match it.
 */

#include "mupdf/fitz.h"
#include "mupdf/pdf.h"

#include "mupdf_shim_cancel.h"

#include <string.h>
#include <limits.h>
#include <float.h>

/* Must match mupdf_shim_parity.h */
#define MUPDF_SHIM_STEXT_HTML 0
#define MUPDF_SHIM_STEXT_XHTML 1
#define MUPDF_SHIM_STEXT_XML 2

/* Deepest outline nesting mupdf_shim_set_toc accepts. */
#define MUPDF_SHIM_MAX_TOC_DEPTH 64

/* ============================================
 * Structured text export
 * ============================================ */

fz_stext_page *mupdf_shim_new_stext_page_with_annots(fz_context *ctx, fz_page *page, const fz_stext_options *opts)
{
    fz_stext_page *text = NULL;
    fz_device *dev = NULL;

    fz_var(text);
    fz_var(dev);

    if (page == NULL) return NULL;

    fz_try(ctx)
    {
        text = fz_new_stext_page(ctx, fz_bound_page(ctx, page));
        dev = fz_new_stext_device(ctx, text, opts);
        mupdf_shim_run_page(ctx, page, dev, fz_identity);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        fz_drop_device(ctx, dev);
    }
    fz_catch(ctx)
    {
        fz_drop_stext_page(ctx, text);
        text = NULL;
    }
    return text;
}

/* /Rotate as PyMuPDF's Page.rotation reports it: reduced to [0, 360), and 0
 * for anything that is not a multiple of 90 (MuPDF itself snaps such values
 * to the nearest multiple, and PyMuPDF leaves them alone). */
static int pymupdf_page_rotation(fz_context *ctx, pdf_page *page)
{
    int rotate = pdf_dict_get_inheritable_int(ctx, page->obj, PDF_NAME(Rotate)) % 360;
    if (rotate < 0) rotate += 360;
    return rotate % 90 != 0 ? 0 : rotate;
}

fz_stext_page *mupdf_shim_new_stext_page_unrotated(fz_context *ctx, fz_page *page, const fz_stext_options *opts, int annots)
{
    fz_stext_page *text = NULL;
    fz_device *dev = NULL;
    pdf_page *ppage = NULL;
    pdf_obj *saved_obj = NULL;
    pdf_obj *flat_obj = NULL;

    fz_var(text);
    fz_var(dev);
    fz_var(ppage);
    fz_var(saved_obj);
    fz_var(flat_obj);

    if (page == NULL) return NULL;

    fz_try(ctx)
    {
        ppage = pdf_page_from_fz_page(ctx, page);
        if (ppage != NULL && pymupdf_page_rotation(ctx, ppage) != 0)
        {
            /* A shallow copy that is not part of the xref, so changing it
             * leaves the document untouched. Everything MuPDF derives from
             * the page while running it (transform, boxes, contents,
             * resources, annotation placement) is read through page->obj. */
            flat_obj = pdf_copy_dict(ctx, ppage->obj);
            pdf_dict_put_int(ctx, flat_obj, PDF_NAME(Rotate), 0);
            saved_obj = ppage->obj;
            ppage->obj = flat_obj;
        }

        text = fz_new_stext_page(ctx, fz_bound_page(ctx, page));
        dev = fz_new_stext_device(ctx, text, opts);
        if (annots)
            mupdf_shim_run_page(ctx, page, dev, fz_identity);
        else
            mupdf_shim_run_page_contents(ctx, page, dev, fz_identity);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        if (saved_obj != NULL) ppage->obj = saved_obj;
        pdf_drop_obj(ctx, flat_obj);
        fz_drop_device(ctx, dev);
    }
    fz_catch(ctx)
    {
        fz_drop_stext_page(ctx, text);
        text = NULL;
    }
    return text;
}

fz_rect mupdf_shim_pymupdf_char_bbox(fz_context *ctx, const fz_stext_line *line, const fz_stext_char *ch)
{
    fz_quad quad = ch->quad;
    fz_rect r;

    /* Horizontal text in a font whose ascender - descender is below 1 gets a
     * quad one font size high. All arithmetic is single precision in the
     * order PyMuPDF uses, so that boxes on the page edge compare the same. */
    if (!line->wmode && ch->font != NULL)
    {
        float asc = fz_font_ascender(ctx, ch->font);
        float dsc = fz_font_descender(ctx, ch->font);
        float span = asc - dsc + FLT_EPSILON;

        if (!(span >= 1))
        {
            float size = ch->size;
            float dx = line->dir.x;
            float dy = line->dir.y;
            fz_matrix unrotate = fz_make_matrix(dx, -dy, dy, dx, 0, 0);
            fz_matrix rotate = fz_make_matrix(dx, dy, -dy, dx, 0, 0);
            float width;

            if (asc < 1e-3)
            {
                /* No usable metrics (e.g. the glyphless font of OCR layers). */
                dsc = -0.1f;
                asc = 0.9f;
                span = 1.0f;
            }
            if (span < 1)
            {
                dsc = dsc / span;
                asc = asc / span;
            }
            span = asc - dsc;
            asc = asc * size / span;
            dsc = dsc * size / span;

            if (dx == -1)
            {
                unrotate.d = 1;
                rotate.d = 1;
            }

            /* Work in a frame with the character origin at (0, 0) and the
             * baseline along the x axis. */
            quad = fz_transform_quad(quad, fz_make_matrix(1, 0, 0, 1, -ch->origin.x, -ch->origin.y));
            quad = fz_transform_quad(quad, unrotate);

            if (dx == 1 && quad.ul.y > 0)
            {
                quad.ul.y = asc;
                quad.ur.y = asc;
                quad.ll.y = dsc;
                quad.lr.y = dsc;
            }
            else
            {
                quad.ul.y = -asc;
                quad.ur.y = -asc;
                quad.ll.y = -dsc;
                quad.lr.y = -dsc;
            }

            if (quad.ll.x < 0)
            {
                quad.ll.x = 0;
                quad.ul.x = 0;
            }
            width = quad.lr.x - quad.ll.x;
            if (width < FLT_EPSILON)
            {
                /* Zero-width box: take the advance from the font. These two
                 * calls are the only ones here that can throw. */
                fz_try(ctx)
                {
                    int glyph = fz_encode_character(ctx, ch->font, ch->c);
                    if (glyph)
                    {
                        float advance = fz_advance_glyph(ctx, ch->font, glyph, line->wmode);
                        quad.lr.x = quad.ll.x + advance * size;
                        quad.ur.x = quad.lr.x;
                    }
                }
                fz_catch(ctx)
                {
                    /* Keep the zero-width box. */
                }
            }

            quad = fz_transform_quad(quad, rotate);
            quad = fz_transform_quad(quad, fz_make_matrix(1, 0, 0, 1, ch->origin.x, ch->origin.y));
        }
    }

    r = fz_rect_from_quad(quad);
    if (line->wmode && r.y1 < r.y0 + ch->size)
        r.y0 = r.y1 - ch->size;
    return r;
}

int mupdf_shim_layout_like_pymupdf(fz_context *ctx, fz_document *doc)
{
    int result = 0;
    if (doc == NULL) return -1;
    fz_try(ctx)
    {
        if (fz_is_document_reflowable(ctx, doc))
            fz_layout_document(ctx, doc, 400, 600, 11);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

fz_buffer *mupdf_shim_stext_to_format(fz_context *ctx, fz_stext_page *text, int format, int id)
{
    fz_buffer *buf = NULL;
    fz_output *out = NULL;

    fz_var(buf);
    fz_var(out);

    fz_try(ctx)
    {
        buf = fz_new_buffer(ctx, 1024);
        out = fz_new_output_with_buffer(ctx, buf);
        switch (format)
        {
        case MUPDF_SHIM_STEXT_HTML:
            fz_print_stext_page_as_html(ctx, out, text, id);
            break;
        case MUPDF_SHIM_STEXT_XHTML:
            fz_print_stext_page_as_xhtml(ctx, out, text, id);
            break;
        case MUPDF_SHIM_STEXT_XML:
            fz_print_stext_page_as_xml(ctx, out, text, id);
            break;
        default:
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "unknown structured text format");
        }
        fz_close_output(ctx, out);
    }
    fz_always(ctx)
    {
        fz_drop_output(ctx, out);
    }
    fz_catch(ctx)
    {
        fz_drop_buffer(ctx, buf);
        buf = NULL;
    }
    return buf;
}

char *mupdf_shim_stext_copy_rect(fz_context *ctx, fz_stext_page *text, fz_rect area, int crlf)
{
    char *s = NULL;
    fz_try(ctx)
    {
        s = fz_copy_rectangle(ctx, text, area, crlf);
    }
    fz_catch(ctx)
    {
        s = NULL;
    }
    return s;
}

void mupdf_shim_free(fz_context *ctx, void *ptr)
{
    fz_free(ctx, ptr);
}

const char *mupdf_shim_font_name_raw(fz_font *font)
{
    return font ? font->name : "";
}

const char *mupdf_shim_image_colorspace_name(fz_context *ctx, fz_image *img)
{
    if (img == NULL || img->colorspace == NULL) return "";
    return fz_colorspace_name(ctx, img->colorspace);
}

float mupdf_shim_font_ascender(fz_context *ctx, fz_font *font)
{
    if (font == NULL) return 0;
    return fz_font_ascender(ctx, font);
}

float mupdf_shim_font_descender(fz_context *ctx, fz_font *font)
{
    if (font == NULL) return 0;
    return fz_font_descender(ctx, font);
}

/* ============================================
 * Rendering
 * ============================================ */

fz_pixmap *mupdf_shim_render_page(fz_context *ctx, fz_page *page, fz_matrix ctm,
                                  fz_colorspace *cs, int alpha, const fz_rect *clip, int annots)
{
    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;

    fz_var(pix);
    fz_var(dev);

    fz_try(ctx)
    {
        fz_rect rect = fz_bound_page(ctx, page);
        fz_irect bbox;

        if (clip)
            rect = fz_intersect_rect(rect, *clip);
        if (fz_is_empty_rect(rect))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "clip does not intersect the page");

        bbox = fz_round_rect(fz_transform_rect(rect, ctm));
        if (fz_is_empty_irect(bbox))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "empty render area");

        pix = fz_new_pixmap_with_bbox(ctx, cs, bbox, NULL, alpha);
        if (alpha)
            fz_clear_pixmap(ctx, pix);
        else
            fz_clear_pixmap_with_value(ctx, pix, 0xFF);

        dev = fz_new_draw_device(ctx, ctm, pix);
        if (annots)
            mupdf_shim_run_page(ctx, page, dev, fz_identity);
        else
            mupdf_shim_run_page_contents(ctx, page, dev, fz_identity);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        fz_drop_device(ctx, dev);
    }
    fz_catch(ctx)
    {
        fz_drop_pixmap(ctx, pix);
        pix = NULL;
    }
    return pix;
}

fz_pixmap *mupdf_shim_convert_pixmap(fz_context *ctx, fz_pixmap *pix, fz_colorspace *cs, int keep_alpha)
{
    fz_pixmap *out = NULL;
    fz_try(ctx)
    {
        out = fz_convert_pixmap(ctx, pix, cs, NULL, NULL, fz_default_color_params, keep_alpha);
    }
    fz_catch(ctx)
    {
        out = NULL;
    }
    return out;
}

fz_buffer *mupdf_shim_pixmap_to_jpeg(fz_context *ctx, fz_pixmap *pix, int quality)
{
    fz_buffer *buf = NULL;
    fz_try(ctx)
    {
        buf = fz_new_buffer_from_pixmap_as_jpeg(ctx, pix, fz_default_color_params, quality, 0);
    }
    fz_catch(ctx)
    {
        buf = NULL;
    }
    return buf;
}

fz_buffer *mupdf_shim_pixmap_to_pnm(fz_context *ctx, fz_pixmap *pix)
{
    fz_buffer *buf = NULL;
    fz_try(ctx)
    {
        buf = fz_new_buffer_from_pixmap_as_pnm(ctx, pix, fz_default_color_params);
    }
    fz_catch(ctx)
    {
        buf = NULL;
    }
    return buf;
}

/* ============================================
 * Saving, encryption, permissions
 * ============================================ */

fz_buffer *mupdf_shim_write_document(fz_context *ctx, pdf_document *doc, const pdf_write_options *opts)
{
    fz_buffer *buf = NULL;
    fz_output *out = NULL;

    fz_var(buf);
    fz_var(out);

    fz_try(ctx)
    {
        buf = fz_new_buffer(ctx, 8192);
        out = fz_new_output_with_buffer(ctx, buf);
        pdf_write_document(ctx, doc, out, opts);
        fz_close_output(ctx, out);
    }
    fz_always(ctx)
    {
        fz_drop_output(ctx, out);
    }
    fz_catch(ctx)
    {
        fz_drop_buffer(ctx, buf);
        buf = NULL;
    }
    return buf;
}

int mupdf_shim_document_is_encrypted(fz_context *ctx, pdf_document *doc)
{
    (void)ctx;
    return doc && doc->crypt ? 1 : 0;
}

int mupdf_shim_document_permissions(fz_context *ctx, pdf_document *doc, int *out)
{
    int result = 0;
    fz_try(ctx)
    {
        *out = pdf_document_permissions(ctx, doc);
    }
    fz_catch(ctx)
    {
        *out = 0;
        result = -1;
    }
    return result;
}

int mupdf_shim_can_save_incrementally(fz_context *ctx, pdf_document *doc)
{
    int result = -1;
    fz_try(ctx)
    {
        result = pdf_can_be_saved_incrementally(ctx, doc) ? 1 : 0;
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

/* ============================================
 * Page tree editing
 * ============================================ */

static int valid_rotation(int rotate)
{
    return rotate == 0 || rotate == 90 || rotate == 180 || rotate == 270;
}

int mupdf_shim_new_page(fz_context *ctx, pdf_document *doc, int at, float width, float height, int rotate)
{
    int result = 0;
    pdf_obj *resources = NULL;
    pdf_obj *page = NULL;
    fz_buffer *contents = NULL;

    fz_var(resources);
    fz_var(page);
    fz_var(contents);

    fz_try(ctx)
    {
        fz_rect mediabox = { 0, 0, width, height };
        int count = pdf_count_pages(ctx, doc);

        if (!(width > 0) || !(height > 0) || !valid_rotation(rotate))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "bad page size or rotation");
        if (at < 0 || at > count)
            at = count;

        resources = pdf_new_dict(ctx, doc, 1);
        contents = fz_new_buffer(ctx, 0);
        page = pdf_add_page(ctx, doc, mediabox, rotate, resources, contents);
        pdf_insert_page(ctx, doc, at, page);
    }
    fz_always(ctx)
    {
        fz_drop_buffer(ctx, contents);
        pdf_drop_obj(ctx, page);
        pdf_drop_obj(ctx, resources);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

/* Copy the annotations of src_page onto dst_page (both page dictionaries).
 * Each annotation dictionary is copied without the keys that point back into
 * the source page tree (/P, /Parent) or at objects that are not carried over
 * (/Popup, /IRT), so grafting it cannot drag the source page tree along. */
static void graft_annots(fz_context *ctx, pdf_graft_map *map, pdf_document *dst,
                         pdf_obj *dst_page, pdf_obj *src_page)
{
    pdf_obj *src_annots = pdf_dict_get(ctx, src_page, PDF_NAME(Annots));
    pdf_obj *dst_annots = NULL;
    int i, n = pdf_array_len(ctx, src_annots);

    for (i = 0; i < n; i++)
    {
        pdf_obj *annot = pdf_array_get(ctx, src_annots, i);
        pdf_obj *subtype = pdf_dict_get(ctx, annot, PDF_NAME(Subtype));
        pdf_obj *copy = NULL;
        pdf_obj *grafted = NULL;
        pdf_obj *ref = NULL;

        if (!pdf_is_dict(ctx, annot))
            continue;
        if (pdf_name_eq(ctx, subtype, PDF_NAME(Widget)) || pdf_name_eq(ctx, subtype, PDF_NAME(Popup)))
            continue;
        if (pdf_name_eq(ctx, subtype, PDF_NAME(Link)))
        {
            /* Only links that leave the document survive a copy unchanged. */
            pdf_obj *action = pdf_dict_get(ctx, annot, PDF_NAME(A));
            if (!pdf_name_eq(ctx, pdf_dict_get(ctx, action, PDF_NAME(S)), PDF_NAME(URI)))
                continue;
        }

        fz_var(copy);
        fz_var(grafted);
        fz_var(ref);

        fz_try(ctx)
        {
            copy = pdf_copy_dict(ctx, annot);
            pdf_dict_del(ctx, copy, PDF_NAME(P));
            pdf_dict_del(ctx, copy, PDF_NAME(Parent));
            pdf_dict_del(ctx, copy, PDF_NAME(Popup));
            pdf_dict_del(ctx, copy, PDF_NAME(IRT));

            grafted = pdf_graft_mapped_object(ctx, map, copy);
            ref = pdf_add_object(ctx, dst, grafted);
            pdf_dict_put(ctx, ref, PDF_NAME(P), dst_page);

            if (!dst_annots)
                dst_annots = pdf_dict_put_array(ctx, dst_page, PDF_NAME(Annots), n);
            pdf_array_push(ctx, dst_annots, ref);
        }
        fz_always(ctx)
        {
            pdf_drop_obj(ctx, ref);
            pdf_drop_obj(ctx, grafted);
            pdf_drop_obj(ctx, copy);
        }
        fz_catch(ctx)
        {
            fz_rethrow(ctx);
        }
    }
}

int mupdf_shim_insert_pdf(fz_context *ctx, pdf_document *dst, pdf_document *src,
                          int from, int to, int start_at, int rotate, int copy_annots)
{
    int inserted = 0;
    pdf_graft_map *map = NULL;

    fz_var(map);
    fz_var(inserted);

    fz_try(ctx)
    {
        int src_count = pdf_count_pages(ctx, src);
        int dst_count = pdf_count_pages(ctx, dst);
        int step, page, at;

        if (dst == src)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "source and target must be different documents");
        if (src_count == 0)
            break;
        if (from < 0 || from >= src_count || to < 0 || to >= src_count)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "source page out of range");
        if (rotate != -1 && !valid_rotation(rotate))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "bad rotation");
        if (start_at < 0 || start_at > dst_count)
            start_at = dst_count;

        map = pdf_new_graft_map(ctx, dst);
        step = from <= to ? 1 : -1;
        at = start_at;
        for (page = from;; page += step)
        {
            pdf_obj *dst_page;

            pdf_graft_mapped_page(ctx, map, at, src, page);
            inserted++;

            dst_page = pdf_lookup_page_obj(ctx, dst, at);
            if (rotate != -1)
                pdf_dict_put_int(ctx, dst_page, PDF_NAME(Rotate), rotate);
            if (copy_annots)
                graft_annots(ctx, map, dst, dst_page, pdf_lookup_page_obj(ctx, src, page));

            at++;
            if (page == to)
                break;
        }
    }
    fz_always(ctx)
    {
        pdf_drop_graft_map(ctx, map);
    }
    fz_catch(ctx)
    {
        inserted = -1;
    }
    return inserted;
}

int mupdf_shim_set_page_rotation(fz_context *ctx, pdf_page *page, int rotate)
{
    int result = 0;
    fz_try(ctx)
    {
        if (!valid_rotation(rotate))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "rotation must be 0, 90, 180 or 270");
        pdf_dict_put_int(ctx, page->obj, PDF_NAME(Rotate), rotate);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_copy_page(fz_context *ctx, pdf_document *doc, int from, int to)
{
    int result = 0;
    pdf_obj *copy = NULL;
    pdf_obj *ref = NULL;

    fz_var(copy);
    fz_var(ref);

    fz_try(ctx)
    {
        int count = pdf_count_pages(ctx, doc);
        pdf_obj *page;

        if (from < 0 || from >= count)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "page out of range");
        if (to < 0 || to > count)
            to = count;

        page = pdf_lookup_page_obj(ctx, doc, from);
        copy = pdf_copy_dict(ctx, page);
        /* Pin the attributes the page inherits from its current parent: the
         * copy may land under a different node of the page tree. */
        pdf_flatten_inheritable_page_items(ctx, copy);
        pdf_dict_del(ctx, copy, PDF_NAME(Parent));
        /* An annotation belongs to exactly one page. */
        pdf_dict_del(ctx, copy, PDF_NAME(Annots));
        pdf_dict_del(ctx, copy, PDF_NAME(StructParents));
        pdf_dict_del(ctx, copy, PDF_NAME(B));

        ref = pdf_add_object(ctx, doc, copy);
        pdf_insert_page(ctx, doc, to, ref);
    }
    fz_always(ctx)
    {
        pdf_drop_obj(ctx, ref);
        pdf_drop_obj(ctx, copy);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_move_page(fz_context *ctx, pdf_document *doc, int from, int to)
{
    int result = 0;
    pdf_obj *page = NULL;

    fz_var(page);

    fz_try(ctx)
    {
        int count = pdf_count_pages(ctx, doc);

        if (from < 0 || from >= count)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "page out of range");
        if (to < 0 || to > count)
            to = count;
        /* Moving a page in front of itself or in front of its successor
         * leaves the order unchanged. */
        if (to == from || to == from + 1)
            break;

        page = pdf_keep_obj(ctx, pdf_lookup_page_obj(ctx, doc, from));
        pdf_flatten_inheritable_page_items(ctx, page);
        pdf_delete_page(ctx, doc, from);
        pdf_insert_page(ctx, doc, to > from ? to - 1 : to, page);
    }
    fz_always(ctx)
    {
        pdf_drop_obj(ctx, page);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

/* ============================================
 * Outline (table of contents) writing
 * ============================================ */

int mupdf_shim_set_toc(fz_context *ctx, pdf_document *doc, int n,
                       const int *levels, const char *const *titles, const int *pages)
{
    int result = 0;
    pdf_obj *outlines = NULL;
    pdf_obj *items = NULL; /* keeps every entry alive while the tree is linked up */
    pdf_obj *item = NULL;
    pdf_obj *dest = NULL;

    fz_var(outlines);
    fz_var(items);
    fz_var(item);
    fz_var(dest);

    fz_try(ctx)
    {
        pdf_obj *root = pdf_dict_get(ctx, pdf_trailer(ctx, doc), PDF_NAME(Root));
        /* open[d] is the most recent entry at depth d; open[0] is the outline root. */
        pdf_obj *open[MUPDF_SHIM_MAX_TOC_DEPTH + 1];
        int page_count = pdf_count_pages(ctx, doc);
        int prev_level = 0;
        int i;

        if (!root)
            fz_throw(ctx, FZ_ERROR_FORMAT, "document has no catalog");
        if (n < 0)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "negative entry count");

        /* Validate everything before touching the document. */
        for (i = 0; i < n; i++)
        {
            int level = levels[i];
            if (level < 1 || level > prev_level + 1 || level > MUPDF_SHIM_MAX_TOC_DEPTH)
                fz_throw(ctx, FZ_ERROR_ARGUMENT, "bad outline level at entry %d", i);
            if (pages[i] < -1 || pages[i] >= page_count)
                fz_throw(ctx, FZ_ERROR_ARGUMENT, "bad outline page at entry %d", i);
            if (!titles[i])
                fz_throw(ctx, FZ_ERROR_ARGUMENT, "missing outline title at entry %d", i);
            prev_level = level;
        }

        pdf_dict_del(ctx, root, PDF_NAME(Outlines));
        if (n == 0)
            break;

        outlines = pdf_add_new_dict(ctx, doc, 4);
        pdf_dict_put(ctx, outlines, PDF_NAME(Type), PDF_NAME(Outlines));
        open[0] = outlines;
        items = pdf_new_array(ctx, doc, n);

        for (i = 0; i < n; i++)
        {
            int level = levels[i];
            pdf_obj *parent = open[level - 1];
            pdf_obj *prev = pdf_dict_get(ctx, parent, PDF_NAME(Last));

            item = pdf_add_new_dict(ctx, doc, 6);
            pdf_dict_put_text_string(ctx, item, PDF_NAME(Title), titles[i]);
            pdf_dict_put(ctx, item, PDF_NAME(Parent), parent);
            if (prev)
            {
                pdf_dict_put(ctx, item, PDF_NAME(Prev), prev);
                pdf_dict_put(ctx, prev, PDF_NAME(Next), item);
            }
            else
            {
                pdf_dict_put(ctx, parent, PDF_NAME(First), item);
            }
            pdf_dict_put(ctx, parent, PDF_NAME(Last), item);

            if (pages[i] >= 0)
            {
                char uri[32];
                fz_snprintf(uri, sizeof uri, "#page=%d", pages[i] + 1);
                dest = pdf_new_dest_from_link(ctx, doc, uri, 0);
                pdf_dict_put(ctx, item, PDF_NAME(Dest), dest);
                pdf_drop_obj(ctx, dest);
                dest = NULL;
            }

            /* Every entry is written collapsed: a negative /Count holding the
             * number of direct children. Only the top level is visible, which
             * is what the outline root's (positive) /Count records. */
            if (level == 1)
                pdf_dict_put_int(ctx, outlines, PDF_NAME(Count),
                                 pdf_dict_get_int(ctx, outlines, PDF_NAME(Count)) + 1);
            else
                pdf_dict_put_int(ctx, parent, PDF_NAME(Count),
                                 pdf_dict_get_int(ctx, parent, PDF_NAME(Count)) - 1);

            pdf_array_push(ctx, items, item);
            open[level] = item; /* borrowed: `items` holds the reference */
            pdf_drop_obj(ctx, item);
            item = NULL;
        }

        pdf_dict_put(ctx, root, PDF_NAME(Outlines), outlines);
    }
    fz_always(ctx)
    {
        pdf_drop_obj(ctx, dest);
        pdf_drop_obj(ctx, item);
        pdf_drop_obj(ctx, items);
        pdf_drop_obj(ctx, outlines);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

/* ============================================
 * Redaction
 * ============================================ */

int mupdf_shim_apply_redactions(fz_context *ctx, pdf_page *page,
                                int black_boxes, int image_method, int line_art, int text)
{
    int result = -1;
    fz_try(ctx)
    {
        pdf_redact_options opts;
        opts.black_boxes = black_boxes;
        opts.image_method = image_method;
        opts.line_art = line_art;
        opts.text = text;
        result = pdf_redact_page(ctx, page->doc, page, &opts) ? 1 : 0;
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

/* ============================================
 * Form filling
 * ============================================ */

int mupdf_shim_is_form_pdf(fz_context *ctx, pdf_document *doc)
{
    int result = 0;
    fz_try(ctx)
    {
        pdf_obj *root = pdf_dict_get(ctx, pdf_trailer(ctx, doc), PDF_NAME(Root));
        pdf_obj *fields = pdf_dict_get(ctx, pdf_dict_get(ctx, root, PDF_NAME(AcroForm)), PDF_NAME(Fields));
        result = pdf_array_len(ctx, fields) > 0 ? 1 : 0;
    }
    fz_catch(ctx)
    {
        result = 0;
    }
    return result;
}

int mupdf_shim_widget_name(fz_context *ctx, pdf_annot *widget, char *buf, size_t size)
{
    int len = -1;
    char *name = NULL;

    fz_var(name);

    fz_try(ctx)
    {
        size_t n;
        name = pdf_load_field_name(ctx, pdf_annot_obj(ctx, widget));
        n = strlen(name);
        if (size > 0)
        {
            size_t copy = n < size - 1 ? n : size - 1;
            memcpy(buf, name, copy);
            buf[copy] = 0;
        }
        len = n > INT_MAX ? INT_MAX : (int)n;
    }
    fz_always(ctx)
    {
        fz_free(ctx, name);
    }
    fz_catch(ctx)
    {
        len = -1;
    }
    return len;
}

int mupdf_shim_widget_field_flags(fz_context *ctx, pdf_annot *widget)
{
    int flags = 0;
    fz_try(ctx) { flags = pdf_annot_field_flags(ctx, widget); }
    fz_catch(ctx) { flags = 0; }
    return flags;
}

int mupdf_shim_widget_max_len(fz_context *ctx, pdf_annot *widget)
{
    int n = 0;
    fz_try(ctx) { n = pdf_text_widget_max_len(ctx, widget); }
    fz_catch(ctx) { n = 0; }
    return n;
}

int mupdf_shim_widget_set_text_value(fz_context *ctx, pdf_annot *widget, const char *value)
{
    int result = -1;
    fz_try(ctx)
    {
        if (pdf_widget_type(ctx, widget) != PDF_WIDGET_TYPE_TEXT)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "not a text field");
        result = pdf_set_text_field_value(ctx, widget, value) ? 1 : 0;
        if (result)
            pdf_update_widget(ctx, widget);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_widget_set_choice_value(fz_context *ctx, pdf_annot *widget, const char *value)
{
    int result = -1;
    fz_try(ctx)
    {
        enum pdf_widget_type type = pdf_widget_type(ctx, widget);
        if (type != PDF_WIDGET_TYPE_COMBOBOX && type != PDF_WIDGET_TYPE_LISTBOX)
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "not a choice field");
        result = pdf_set_choice_field_value(ctx, widget, value) ? 1 : 0;
        if (result)
            pdf_update_widget(ctx, widget);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_widget_choice_options(fz_context *ctx, pdf_annot *widget, int exportval, const char **opts, int max)
{
    int n = -1;
    fz_try(ctx)
    {
        n = pdf_choice_widget_options(ctx, widget, exportval, NULL);
        if (n > 0 && opts && max >= n)
            pdf_choice_widget_options(ctx, widget, exportval, opts);
    }
    fz_catch(ctx)
    {
        n = -1;
    }
    return n;
}

static int widget_is_toggle(fz_context *ctx, pdf_annot *widget)
{
    enum pdf_widget_type type = pdf_widget_type(ctx, widget);
    return type == PDF_WIDGET_TYPE_CHECKBOX || type == PDF_WIDGET_TYPE_RADIOBUTTON;
}

static int widget_is_on(fz_context *ctx, pdf_annot *widget)
{
    pdf_obj *as = pdf_dict_get(ctx, pdf_annot_obj(ctx, widget), PDF_NAME(AS));
    return pdf_is_name(ctx, as) && !pdf_name_eq(ctx, as, PDF_NAME(Off));
}

int mupdf_shim_widget_is_checked(fz_context *ctx, pdf_annot *widget)
{
    int result = -1;
    fz_try(ctx)
    {
        if (!widget_is_toggle(ctx, widget))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "not a checkbox or radio button");
        result = widget_is_on(ctx, widget);
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_widget_set_checked(fz_context *ctx, pdf_annot *widget, int on)
{
    int result = 0;
    fz_try(ctx)
    {
        if (!widget_is_toggle(ctx, widget))
            fz_throw(ctx, FZ_ERROR_ARGUMENT, "not a checkbox or radio button");
        if (widget_is_on(ctx, widget) != (on != 0))
        {
            pdf_toggle_widget(ctx, widget);
            /* A radio button flagged NoToggleToOff refuses to switch off. */
            if (widget_is_on(ctx, widget) != (on != 0))
                fz_throw(ctx, FZ_ERROR_ARGUMENT, "widget state did not change");
            pdf_update_widget(ctx, widget);
        }
    }
    fz_catch(ctx)
    {
        result = -1;
    }
    return result;
}

int mupdf_shim_widget_update(fz_context *ctx, pdf_annot *widget)
{
    int result = 0;
    fz_try(ctx) { pdf_update_widget(ctx, widget); }
    fz_catch(ctx) { result = -1; }
    return result;
}
