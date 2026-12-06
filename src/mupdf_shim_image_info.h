/**
 * MuPDF shim: per-page drawn-image information (PyMuPDF `page.get_image_info()`).
 *
 * Same contract as mupdf_shim.h: every throwing MuPDF call is wrapped in
 * fz_try/fz_catch and failure is reported through the return value.
 *
 * Kept in its own header/source pair so this feature does not touch the
 * shared shims.
 */

#ifndef MUPDF_SHIM_IMAGE_INFO_H
#define MUPDF_SHIM_IMAGE_INFO_H

#include "mupdf_shim.h"

/* One image block of the page's structured text, as PyMuPDF's
 * TextPage.extractIMGINFO() reports it. */
typedef struct {
    int number;           /* index of the block in the text page (text blocks count too) */
    fz_rect bbox;         /* unit square transformed by `transform` */
    fz_matrix transform;  /* image space -> page space */
    int width;
    int height;
    int cs_n;             /* colorants of the image colorspace, 0 for none */
    char *cs_name;        /* fz_colorspace_name(), "None" for none; fz_malloc'ed */
    int xres;
    int yres;
    int bpc;
    int64_t size;         /* compressed stream length, 0 if not compressed (see `hashes`) */
    int has_mask;
    int has_digest;
    unsigned char digest[16]; /* MD5 of the decoded pixmap, if `hashes` */
} mupdf_shim_drawn_image;

/* Run the page through a structured-text device with FZ_STEXT_PRESERVE_IMAGES
 * exactly as PyMuPDF's get_image_info() does (page contents, annotations and
 * widgets; PDF page rotation treated as 0) and return its image blocks.
 *
 * With `hashes`, each entry also gets the MD5 of its decoded pixmap, and
 * `size` falls back to w*h*n for images without a compressed buffer.
 *
 * On success stores a fz_malloc'ed array in *out (NULL when there are no
 * images) and returns the entry count; returns -1 on error. Free with
 * mupdf_shim_drop_drawn_images. */
int mupdf_shim_page_drawn_images(fz_context *ctx, fz_page *page, int hashes, mupdf_shim_drawn_image **out);

void mupdf_shim_drop_drawn_images(fz_context *ctx, mupdf_shim_drawn_image *images, int count);

/* Number of image blocks mupdf_shim_page_drawn_images() would return, found
 * with a device that only counts image and shading draws (no text page, no
 * shading rasterisation). Returns -1 on error. */
int mupdf_shim_page_count_drawn_images(fz_context *ctx, fz_page *page);

/* One image XObject from the page's /Resources tree, in PyMuPDF
 * get_images() order, with the MD5 of its decoded pixmap. */
typedef struct {
    int xref;
    unsigned char digest[16];
} mupdf_shim_xref_digest;

/* Digests of every image XObject PyMuPDF's page.get_images() lists for this
 * page (mupdf_shim_page_image_list order). Images that fail to
 * decode are skipped. On success stores a fz_malloc'ed array in *out (NULL
 * when there are none) and returns the count; returns -1 on error. Free
 * with mupdf_shim_free_xref_digests. */
int mupdf_shim_page_image_xref_digests(fz_context *ctx, pdf_page *page, mupdf_shim_xref_digest **out);

void mupdf_shim_free_xref_digests(fz_context *ctx, mupdf_shim_xref_digest *digests);

#endif /* MUPDF_SHIM_IMAGE_INFO_H */
