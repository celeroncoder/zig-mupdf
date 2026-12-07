/**
 * MuPDF shim: per-page drawn-image information. See mupdf_shim_images.h.
 *
 * Mirrors PyMuPDF 1.28 / 2.x:
 *   page.get_image_info()  -> page.get_textpage(flags=TEXT_PRESERVE_IMAGES)
 *                             (rotation temporarily set to 0, then
 *                             fz_run_page into an stext device) followed by
 *                             TextPage.extractIMGINFO(hashes).
 *   xrefs=True             -> MD5 of every image in page.get_images()
 *                             (mupdf_shim_page_image_list, same order),
 *                             matched against the image blocks' MD5.
 */

#include "mupdf_shim_image_info.h"
#include "mupdf_shim_images.h"
#include "mupdf_shim_cancel.h"

#include <string.h>

/* ============================================
 * Page transform with /Rotate treated as 0
 * ============================================ */

/* Normalise a PDF box the way pdf_page_obj_transform_box() does. */
static fz_rect normalise_box(fz_rect box)
{
    if (fz_is_empty_rect(box))
        box = fz_make_rect(0, 0, 612, 792);
    box.x0 = fz_min(box.x0, box.x1);
    box.y0 = fz_min(box.y0, box.y1);
    box.x1 = fz_max(box.x0, box.x1);
    box.y1 = fz_max(box.y0, box.y1);
    if (box.x1 - box.x0 < 1 || box.y1 - box.y0 < 1)
        box = fz_unit_rect;
    return box;
}

/* pdf_page_obj_transform_box(FZ_CROP_BOX) with rotate forced to 0, i.e. the
 * page transform and bounds PyMuPDF sees after page.set_rotation(0). */
static void unrotated_page_transform(fz_context *ctx, pdf_obj *pageobj, fz_rect *bounds, fz_matrix *page_ctm)
{
    float userunit = pdf_dict_get_real_default(ctx, pageobj, PDF_NAME(UserUnit), 1);
    fz_rect mediabox = pdf_to_rect(ctx, pdf_dict_get_inheritable(ctx, pageobj, PDF_NAME(MediaBox)));
    pdf_obj *crop = pdf_dict_get_inheritable(ctx, pageobj, PDF_NAME(CropBox));
    fz_rect usedbox = crop ? fz_intersect_rect(mediabox, pdf_to_rect(ctx, crop)) : mediabox;
    fz_rect origin;
    fz_matrix ctm;

    usedbox = normalise_box(usedbox);

    ctm = fz_scale(userunit, -userunit);

    if (!pdf_is_array(ctx, crop))
        crop = pdf_dict_get_inheritable(ctx, pageobj, PDF_NAME(MediaBox));
    origin = normalise_box(fz_intersect_rect(pdf_to_rect(ctx, crop), mediabox));
    origin = fz_transform_rect(origin, ctm);
    ctm = fz_concat(ctm, fz_translate(-origin.x0, -origin.y0));

    *page_ctm = ctm;
    *bounds = fz_transform_rect(usedbox, ctm);
}

/* The transform to pass to fz_run_page() so a rotated PDF page is laid out
 * as if its /Rotate were 0, plus the matching page bounds. Non-PDF and
 * unrotated pages get the identity and fz_bound_page(). */
static fz_matrix unrotated_run_ctm(fz_context *ctx, fz_page *page, fz_rect *bounds)
{
    pdf_page *pdfpage = pdf_page_from_fz_page(ctx, page);
    fz_matrix rotated, unrotated;

    if (pdfpage == NULL || pdf_to_int(ctx, pdf_dict_get_inheritable(ctx, pdfpage->obj, PDF_NAME(Rotate))) == 0)
    {
        *bounds = fz_bound_page(ctx, page);
        return fz_identity;
    }

    pdf_page_transform(ctx, pdfpage, NULL, &rotated);
    unrotated_page_transform(ctx, pdfpage->obj, bounds, &unrotated);
    /* fz_run_page() applies `ctm` after the page's own transform. */
    return fz_concat(fz_invert_matrix(rotated), unrotated);
}

/* ============================================
 * Image info (stext pass)
 * ============================================ */

/* MD5 of the image decoded at full size, as PyMuPDF computes it. */
static int image_digest(fz_context *ctx, fz_image *img, unsigned char digest[16])
{
    fz_pixmap *pix = NULL;
    int ok = 0;
    fz_irect infinite = fz_infinite_irect;
    fz_matrix ctm = fz_scale((float)img->w, (float)img->h);

    fz_var(pix);
    fz_try(ctx)
    {
        pix = fz_get_pixmap_from_image(ctx, img, &infinite, &ctm, NULL, NULL);
        fz_md5_pixmap(ctx, pix, digest);
        ok = 1;
    }
    fz_always(ctx)
        fz_drop_pixmap(ctx, pix);
    fz_catch(ctx)
    {
        fz_rethrow_if(ctx, FZ_ERROR_SYSTEM);
        fz_report_error(ctx);
        ok = 0;
    }
    return ok;
}

void mupdf_shim_drop_drawn_images(fz_context *ctx, mupdf_shim_drawn_image *images, int count)
{
    int i;
    if (images == NULL) return;
    for (i = 0; i < count; i++)
        fz_free(ctx, images[i].cs_name);
    fz_free(ctx, images);
}

int mupdf_shim_page_drawn_images(fz_context *ctx, fz_page *page, int hashes, mupdf_shim_drawn_image **out)
{
    fz_stext_page *text = NULL;
    fz_device *dev = NULL;
    mupdf_shim_drawn_image *images = NULL;
    int count = 0;
    int failed = 0;

    fz_var(text);
    fz_var(dev);
    fz_var(images);
    fz_var(count);

    if (out == NULL) return -1;
    *out = NULL;
    if (page == NULL) return -1;

    fz_try(ctx)
    {
        fz_stext_options opts;
        fz_stext_block *block;
        fz_rect bounds;
        fz_matrix ctm = unrotated_run_ctm(ctx, page, &bounds);
        int total = 0;
        int number = 0;

        memset(&opts, 0, sizeof opts);
        opts.flags = FZ_STEXT_PRESERVE_IMAGES;

        text = fz_new_stext_page(ctx, bounds);
        dev = fz_new_stext_device(ctx, text, &opts);
        mupdf_shim_run_page(ctx, page, dev, ctm);
        fz_close_device(ctx, dev);

        for (block = text->first_block; block; block = block->next)
            if (block->type == FZ_STEXT_BLOCK_IMAGE)
                total++;

        if (total > 0)
            images = fz_calloc(ctx, total, sizeof *images);

        for (block = text->first_block; block; block = block->next, number++)
        {
            mupdf_shim_drawn_image *e;
            fz_image *img;
            fz_compressed_buffer *cbuf;

            if (block->type != FZ_STEXT_BLOCK_IMAGE)
                continue;

            img = block->u.i.image;
            e = &images[count];
            e->number = number;
            e->bbox = block->bbox;
            e->transform = block->u.i.transform;
            e->width = img->w;
            e->height = img->h;
            e->cs_n = fz_colorspace_n(ctx, img->colorspace);
            e->cs_name = fz_strdup(ctx, fz_colorspace_name(ctx, img->colorspace));
            count++;
            e->xres = img->xres;
            e->yres = img->yres;
            e->bpc = img->bpc;
            e->has_mask = img->mask != NULL;
            cbuf = fz_compressed_image_buffer(ctx, img);
            e->size = cbuf ? (int64_t)fz_compressed_buffer_size(cbuf) : 0;
            if (hashes)
            {
                e->has_digest = image_digest(ctx, img, e->digest);
                if (e->size == 0)
                    e->size = (int64_t)img->w * img->h * img->n;
            }
        }
    }
    fz_always(ctx)
    {
        fz_drop_device(ctx, dev);
        fz_drop_stext_page(ctx, text);
    }
    fz_catch(ctx)
    {
        fz_report_error(ctx);
        failed = 1;
    }

    if (failed)
    {
        mupdf_shim_drop_drawn_images(ctx, images, count);
        return -1;
    }
    *out = images;
    return count;
}

/* ============================================
 * Image count (counting device)
 * ============================================ */

/* Counts exactly the draws for which the stext device would add an image
 * block with FZ_STEXT_PRESERVE_IMAGES: fill_image, fill_image_mask and
 * fill_shade with alpha >= 0.5 (see fz_stext_fill_image). Shadings are not
 * rasterised and no text page is built. */
typedef struct {
    fz_device super;
    int count;
} count_images_device;

static void count_fill_image(fz_context *ctx, fz_device *dev, fz_image *img, fz_matrix ctm, float alpha, fz_color_params color_params)
{
    (void)ctx; (void)img; (void)ctm; (void)color_params;
    if (alpha >= 0.5f)
        ((count_images_device *)dev)->count++;
}

static void count_fill_image_mask(fz_context *ctx, fz_device *dev, fz_image *img, fz_matrix ctm,
    fz_colorspace *cs, const float *color, float alpha, fz_color_params color_params)
{
    (void)cs; (void)color;
    count_fill_image(ctx, dev, img, ctm, alpha, color_params);
}

static void count_fill_shade(fz_context *ctx, fz_device *dev, fz_shade *shade, fz_matrix ctm, float alpha, fz_color_params color_params)
{
    (void)ctx; (void)shade; (void)ctm; (void)color_params;
    if (alpha >= 0.5f)
        ((count_images_device *)dev)->count++;
}

int mupdf_shim_page_count_drawn_images(fz_context *ctx, fz_page *page)
{
    count_images_device *dev = NULL;
    int count = -1;

    fz_var(dev);
    fz_var(count);

    if (page == NULL) return -1;

    fz_try(ctx)
    {
        dev = fz_new_derived_device(ctx, count_images_device);
        dev->super.fill_image = count_fill_image;
        dev->super.fill_image_mask = count_fill_image_mask;
        dev->super.fill_shade = count_fill_shade;
        mupdf_shim_run_page(ctx, page, &dev->super, fz_identity);
        fz_close_device(ctx, &dev->super);
        count = dev->count;
    }
    fz_always(ctx)
        fz_drop_device(ctx, (fz_device *)dev);
    fz_catch(ctx)
    {
        fz_report_error(ctx);
        count = -1;
    }
    return count;
}

/* ============================================
 * xref digests (page.get_images() order)
 * ============================================ */

void mupdf_shim_free_xref_digests(fz_context *ctx, mupdf_shim_xref_digest *digests)
{
    fz_free(ctx, digests);
}

int mupdf_shim_page_image_xref_digests(fz_context *ctx, pdf_page *page, mupdf_shim_xref_digest **out)
{
    mupdf_shim_image_entry *list = NULL;
    mupdf_shim_xref_digest *items = NULL;
    fz_image *img = NULL;
    pdf_obj *ref = NULL;
    int n, i, j;
    int count = 0;
    int failed = 0;

    fz_var(items);
    fz_var(img);
    fz_var(ref);
    fz_var(count);

    if (out == NULL) return -1;
    *out = NULL;
    if (page == NULL) return -1;

    /* page.get_images() order, duplicates included. */
    n = mupdf_shim_page_image_list(ctx, page, 0, &list);
    if (n < 0) return -1;
    if (n == 0) return 0;

    fz_try(ctx)
    {
        pdf_document *doc = page->doc;
        int xref_len = pdf_xref_len(ctx, doc);

        items = fz_calloc(ctx, n, sizeof *items);

        /* Decode each listed image (Pixmap(doc, xref)) and keep the ones
         * that decode. A repeated xref reuses the first digest. */
        for (i = 0; i < n; i++)
        {
            int xref = list[i].xref;
            int done = 0;

            if (xref < 1 || xref >= xref_len)
                continue;
            for (j = 0; j < count; j++)
            {
                if (items[j].xref == xref)
                {
                    items[count++] = items[j];
                    done = 1;
                    break;
                }
            }
            if (done)
                continue;

            fz_try(ctx)
            {
                ref = pdf_new_indirect(ctx, doc, xref, 0);
                img = pdf_load_image(ctx, doc, ref);
                if (image_digest(ctx, img, items[count].digest))
                {
                    items[count].xref = xref;
                    count++;
                }
            }
            fz_always(ctx)
            {
                fz_drop_image(ctx, img);
                img = NULL;
                pdf_drop_obj(ctx, ref);
                ref = NULL;
            }
            fz_catch(ctx)
            {
                fz_rethrow_if(ctx, FZ_ERROR_SYSTEM);
                fz_report_error(ctx);
            }
        }
    }
    fz_always(ctx)
        fz_free(ctx, list);
    fz_catch(ctx)
    {
        fz_report_error(ctx);
        failed = 1;
    }

    if (failed || count == 0)
    {
        fz_free(ctx, items);
        return failed ? -1 : 0;
    }
    *out = items;
    return count;
}
