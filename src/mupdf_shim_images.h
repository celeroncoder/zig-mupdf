/*
 * Image listing and raw image extraction, matching PyMuPDF's
 * `page.get_images(full=True)` and `doc.extract_image(xref)`.
 *
 * Kept apart from mupdf_shim.c so the two can change independently.
 */
#ifndef MUPDF_SHIM_IMAGES_H
#define MUPDF_SHIM_IMAGES_H

#include "mupdf/fitz.h"
#include "mupdf/pdf.h"

/*
 * One `page.get_images(full=True)` entry. The strings point into the
 * document's objects (or are static): valid while the document is open and
 * the referenced objects are not replaced.
 */
typedef struct {
    int xref;               /* image xref (0 for a direct image dictionary) */
    int smask;              /* xref of /SMask or /Mask (0 if none / not a reference) */
    int width;
    int height;
    int bpc;
    int n_components;       /* components of the loaded colorspace (0 if unknown) */
    const char *colorspace; /* /ColorSpace name, or first element of the array */
    const char *alt_colorspace; /* alternate colorspace of Separation / DeviceN */
    const char *name;       /* key in the /XObject dictionary */
    const char *filter;     /* /Filter name, or first element of the array */
    int referencer;         /* xref of the Form XObject that lists it, 0 for the page */
} mupdf_shim_image_entry;

/*
 * List every image in the page's resources, recursing into Form XObjects the
 * way PyMuPDF's JM_scan_resources does (same order, same duplicates).
 * On success returns the count and stores a fz_malloc'ed array in *out (NULL
 * when the count is 0); free it with mupdf_shim_free. Returns -1 on error.
 * `with_components` also loads each colorspace to fill n_components.
 */
int mupdf_shim_page_image_list(fz_context *ctx, pdf_page *page, int with_components,
                               mupdf_shim_image_entry **out);

/* What `doc.extract_image(xref)` returns. */
typedef struct {
    fz_buffer *buffer;      /* image file bytes; drop with fz_drop_buffer */
    const char *ext;        /* static string: "png", "jpeg", "jpx", ... */
    int width;
    int height;
    int n;                  /* components (PyMuPDF "colorspace") */
    int bpc;
    int xres;
    int yres;
    int smask;
    char *cs_name;          /* fz_malloc'ed; free with mupdf_shim_free */
} mupdf_shim_extracted_image;

#define MUPDF_SHIM_EXTRACT_OK 0
#define MUPDF_SHIM_EXTRACT_ERROR (-1)
#define MUPDF_SHIM_EXTRACT_BAD_XREF (-2)
#define MUPDF_SHIM_EXTRACT_NOT_IMAGE (-3)

/*
 * Extract the image at `xref`: the stored stream when it is a standalone
 * image file (JPEG, JPX, ...), otherwise a re-encoding chosen like PyMuPDF
 * (PNG; CMYK JPEG re-encoded as inverted JPEG at quality 95).
 * Returns one of the MUPDF_SHIM_EXTRACT_* codes; on success the caller owns
 * out->buffer and out->cs_name.
 */
int mupdf_shim_extract_image(fz_context *ctx, pdf_document *doc, int xref,
                             mupdf_shim_extracted_image *out);

#endif
