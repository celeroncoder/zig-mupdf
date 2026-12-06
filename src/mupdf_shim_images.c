/*
 * Image listing and raw image extraction (PyMuPDF `get_images(full=True)` /
 * `extract_image`). See mupdf_shim_images.h.
 *
 * Every exported function catches MuPDF exceptions and reports them through
 * its return value, so nothing longjmps across the Zig boundary.
 */
#include "mupdf_shim_images.h"

#include <string.h>

/* ============================================
 * page.get_images(full=True)
 * ============================================ */

typedef struct {
    int with_components;
    mupdf_shim_image_entry *items;
    int len, cap;
    /* Form XObject xrefs already scanned (PyMuPDF's `tracer`). */
    int *tracer;
    int tlen, tcap;
    /* Resource dictionaries currently marked, so they can be unmarked
     * if an exception unwinds the scan. */
    pdf_obj **marked;
    int mlen, mcap;
} image_scan;

static void scan_push_entry(fz_context *ctx, image_scan *st, const mupdf_shim_image_entry *e)
{
    if (st->len == st->cap)
    {
        int cap = st->cap ? st->cap * 2 : 32;
        st->items = fz_realloc_array(ctx, st->items, cap, mupdf_shim_image_entry);
        st->cap = cap;
    }
    st->items[st->len++] = *e;
}

static int scan_traced(image_scan *st, int xref)
{
    for (int i = 0; i < st->tlen; i++)
        if (st->tracer[i] == xref)
            return 1;
    return 0;
}

static void scan_trace(fz_context *ctx, image_scan *st, int xref)
{
    if (st->tlen == st->tcap)
    {
        int cap = st->tcap ? st->tcap * 2 : 16;
        st->tracer = fz_realloc_array(ctx, st->tracer, cap, int);
        st->tcap = cap;
    }
    st->tracer[st->tlen++] = xref;
}

/* Reserve a slot on the mark stack before marking so that marking never
 * happens without a record of it. */
static void scan_reserve_mark(fz_context *ctx, image_scan *st)
{
    if (st->mlen == st->mcap)
    {
        int cap = st->mcap ? st->mcap * 2 : 16;
        st->marked = fz_realloc_array(ctx, st->marked, cap, pdf_obj *);
        st->mcap = cap;
    }
}

/* PyMuPDF JM_gather_images. */
static void gather_images(fz_context *ctx, image_scan *st, pdf_obj *dict, int stream_xref)
{
    int n = pdf_dict_len(ctx, dict);
    for (int i = 0; i < n; i++)
    {
        pdf_obj *refname = pdf_dict_get_key(ctx, dict, i);
        pdf_obj *imagedict = pdf_dict_get_val(ctx, dict, i);
        if (!pdf_is_dict(ctx, imagedict))
        {
            fz_warn(ctx, "'%s' is no image dict (%d 0 R)", pdf_to_name(ctx, refname), pdf_to_num(ctx, imagedict));
            continue;
        }

        pdf_obj *type = pdf_dict_get(ctx, imagedict, PDF_NAME(Subtype));
        if (!pdf_name_eq(ctx, type, PDF_NAME(Image)))
            continue;

        mupdf_shim_image_entry e;
        memset(&e, 0, sizeof e);
        e.xref = pdf_to_num(ctx, imagedict);

        pdf_obj *smask = pdf_dict_geta(ctx, imagedict, PDF_NAME(SMask), PDF_NAME(Mask));
        if (smask)
            e.smask = pdf_to_num(ctx, smask);

        pdf_obj *filter = pdf_dict_geta(ctx, imagedict, PDF_NAME(Filter), PDF_NAME(F));
        if (pdf_is_array(ctx, filter))
            filter = pdf_array_get(ctx, filter, 0);

        pdf_obj *altcs = NULL;
        pdf_obj *cs = pdf_dict_geta(ctx, imagedict, PDF_NAME(ColorSpace), PDF_NAME(CS));
        if (pdf_is_array(ctx, cs))
        {
            pdf_obj *cses = cs;
            cs = pdf_array_get(ctx, cses, 0);
            if (pdf_name_eq(ctx, cs, PDF_NAME(DeviceN)) || pdf_name_eq(ctx, cs, PDF_NAME(Separation)))
            {
                altcs = pdf_array_get(ctx, cses, 2);
                if (pdf_is_array(ctx, altcs))
                    altcs = pdf_array_get(ctx, altcs, 0);
            }
        }

        e.width = pdf_to_int(ctx, pdf_dict_geta(ctx, imagedict, PDF_NAME(Width), PDF_NAME(W)));
        e.height = pdf_to_int(ctx, pdf_dict_geta(ctx, imagedict, PDF_NAME(Height), PDF_NAME(H)));
        e.bpc = pdf_to_int(ctx, pdf_dict_geta(ctx, imagedict, PDF_NAME(BitsPerComponent), PDF_NAME(BPC)));
        e.colorspace = pdf_to_name(ctx, cs);
        e.alt_colorspace = pdf_to_name(ctx, altcs);
        e.name = pdf_to_name(ctx, refname);
        e.filter = pdf_to_name(ctx, filter);
        e.referencer = stream_xref;

        if (st->with_components && pdf_dict_geta(ctx, imagedict, PDF_NAME(ColorSpace), PDF_NAME(CS)))
        {
            fz_colorspace *fzcs = NULL;
            fz_var(fzcs);
            fz_try(ctx)
            {
                fzcs = pdf_load_colorspace(ctx, pdf_dict_geta(ctx, imagedict, PDF_NAME(ColorSpace), PDF_NAME(CS)));
                e.n_components = fz_colorspace_n(ctx, fzcs);
            }
            fz_always(ctx)
                fz_drop_colorspace(ctx, fzcs);
            fz_catch(ctx)
            {
                fz_rethrow_if(ctx, FZ_ERROR_TRYLATER);
                fz_rethrow_if(ctx, FZ_ERROR_SYSTEM);
                fz_report_error(ctx);
                e.n_components = 0;
            }
        }

        scan_push_entry(ctx, st, &e);
    }
}

/* PyMuPDF JM_scan_resources(what=2), without nested fz_try per level. */
static void scan_resources(fz_context *ctx, image_scan *st, pdf_obj *rsrc, int stream_xref)
{
    scan_reserve_mark(ctx, st);
    if (pdf_mark_obj(ctx, rsrc))
    {
        fz_warn(ctx, "Circular dependencies! Consider page cleaning.");
        return;
    }
    st->marked[st->mlen++] = rsrc;

    pdf_obj *xobj = pdf_dict_get(ctx, rsrc, PDF_NAME(XObject));
    gather_images(ctx, st, xobj, stream_xref);

    /* Recurse into XObjects that have their own /Resources. */
    int n = pdf_dict_len(ctx, xobj);
    for (int i = 0; i < n; i++)
    {
        pdf_obj *obj = pdf_dict_get_val(ctx, xobj, i);
        int sxref = pdf_is_stream(ctx, obj) ? pdf_to_num(ctx, obj) : 0;
        pdf_obj *subrsrc = pdf_dict_get(ctx, obj, PDF_NAME(Resources));
        if (!subrsrc)
            continue;
        if (scan_traced(st, sxref))
        {
            /* PyMuPDF stops scanning this level here. */
            fz_warn(ctx, "Circular dependencies! Consider page cleaning.");
            break;
        }
        scan_trace(ctx, st, sxref);
        scan_resources(ctx, st, subrsrc, sxref);
    }

    st->mlen--;
    pdf_unmark_obj(ctx, rsrc);
}

int mupdf_shim_page_image_list(fz_context *ctx, pdf_page *page, int with_components,
                               mupdf_shim_image_entry **out)
{
    image_scan st;
    memset(&st, 0, sizeof st);
    st.with_components = with_components;
    int result = -1;

    *out = NULL;
    fz_try(ctx)
    {
        pdf_obj *rsrc = pdf_dict_get_inheritable(ctx, page->obj, PDF_NAME(Resources));
        if (rsrc)
            scan_resources(ctx, &st, rsrc, 0);
        result = st.len;
    }
    fz_always(ctx)
    {
        while (st.mlen > 0)
            pdf_unmark_obj(ctx, st.marked[--st.mlen]);
        fz_free(ctx, st.marked);
        fz_free(ctx, st.tracer);
    }
    fz_catch(ctx)
    {
        fz_report_error(ctx);
        fz_free(ctx, st.items);
        return -1;
    }

    if (result == 0)
        fz_free(ctx, st.items);
    else
        *out = st.items;
    return result;
}

/* ============================================
 * doc.extract_image(xref)
 * ============================================ */

/* PyMuPDF JM_image_extension. */
static const char *image_extension(int type)
{
    switch (type)
    {
    case FZ_IMAGE_FAX: return "fax";
    case FZ_IMAGE_RAW: return "raw";
    case FZ_IMAGE_FLATE: return "flate";
    case FZ_IMAGE_LZW: return "lzw";
    case FZ_IMAGE_RLD: return "rld";
    case FZ_IMAGE_BMP: return "bmp";
    case FZ_IMAGE_GIF: return "gif";
    case FZ_IMAGE_JBIG2: return "jb2";
    case FZ_IMAGE_JPEG: return "jpeg";
    case FZ_IMAGE_JPX: return "jpx";
    case FZ_IMAGE_JXR: return "jxr";
    case FZ_IMAGE_PNG: return "png";
    case FZ_IMAGE_PNM: return "pnm";
    case FZ_IMAGE_TIFF: return "tiff";
    default: return "n/a";
    }
}

int mupdf_shim_extract_image(fz_context *ctx, pdf_document *doc, int xref,
                             mupdf_shim_extracted_image *out)
{
    pdf_obj *obj = NULL;
    fz_image *img = NULL;
    fz_buffer *res = NULL;
    int code = MUPDF_SHIM_EXTRACT_OK;

    memset(out, 0, sizeof *out);
    fz_var(obj);
    fz_var(img);
    fz_var(res);
    fz_var(code);

    fz_try(ctx)
    {
        if (xref < 1 || xref > pdf_xref_len(ctx, doc) - 1)
        {
            code = MUPDF_SHIM_EXTRACT_BAD_XREF;
            break;
        }

        obj = pdf_new_indirect(ctx, doc, xref, 0);
        pdf_obj *subtype = pdf_dict_get(ctx, obj, PDF_NAME(Subtype));
        if (!pdf_name_eq(ctx, subtype, PDF_NAME(Image)))
        {
            code = MUPDF_SHIM_EXTRACT_NOT_IMAGE;
            break;
        }

        pdf_obj *o = pdf_dict_geta(ctx, obj, PDF_NAME(SMask), PDF_NAME(Mask));
        out->smask = o ? pdf_to_num(ctx, o) : 0;

        img = pdf_load_image(ctx, doc, obj);

        /* PyMuPDF _make_image_dict. */
        int type = fz_compressed_image_type(ctx, img);
        const char *ext = image_extension(type);
        fz_compressed_buffer *cbuf = fz_compressed_image_buffer(ctx, img);

        if (!cbuf || type == FZ_IMAGE_JBIG2 || type == FZ_IMAGE_UNKNOWN || type < FZ_IMAGE_BMP)
        {
            /* Not a standalone image file: convert to PNG. */
            res = fz_new_buffer_from_image_as_png(ctx, img, fz_default_color_params);
            ext = "png";
        }
        else if (type == FZ_IMAGE_JPEG && img->n == 4)
        {
            /* CMYK JPEG: re-encode with inverted CMYK (PyMuPDF passes 1
             * for MuPDF < 1.29). */
            res = fz_new_buffer_from_image_as_jpeg(ctx, img, fz_default_color_params, 95, 1);
        }
        else
        {
            res = fz_keep_buffer(ctx, cbuf->buffer);
        }

        out->ext = ext;
        out->width = img->w;
        out->height = img->h;
        out->n = img->n;
        out->bpc = img->bpc;
        out->xres = img->xres;
        out->yres = img->yres;
        out->cs_name = fz_strdup(ctx, fz_colorspace_name(ctx, img->colorspace));
        out->buffer = res;
        res = NULL;
    }
    fz_always(ctx)
    {
        fz_drop_buffer(ctx, res);
        fz_drop_image(ctx, img);
        pdf_drop_obj(ctx, obj);
    }
    fz_catch(ctx)
    {
        fz_report_error(ctx);
        fz_drop_buffer(ctx, out->buffer);
        fz_free(ctx, out->cs_name);
        memset(out, 0, sizeof *out);
        return MUPDF_SHIM_EXTRACT_ERROR;
    }

    if (code != MUPDF_SHIM_EXTRACT_OK)
        memset(out, 0, sizeof *out);
    return code;
}
