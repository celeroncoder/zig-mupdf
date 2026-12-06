/**
 * MuPDF shim: cooperative cancellation (fz_cookie) for page runs.
 *
 * A caller attaches one `mupdf_shim_cancel` to a context. Every shim that
 * interprets a page then hands its cookie to MuPDF, which polls
 * `cookie.abort` between content-stream operators (PDF), display-list nodes
 * and page elements (XPS) and stops early when it is set.
 *
 * MuPDF returns *normally* from a run it stopped, with whatever was drawn so
 * far. The run helpers below turn that into an FZ_ERROR_ABORT throw, so no
 * shim ever returns a half-extracted text page or half-rendered pixmap as a
 * result; each shim's own fz_always/fz_catch frees what it had built.
 *
 * This is cooperative: code that does not poll the cookie (opening and
 * repairing a document, decoding one image, rasterising one path, HTML/EPUB
 * layout, SVG) runs to the end of that step before the abort is noticed.
 *
 * The struct lives in the context's user pointer (fz_set_user_context), which
 * zig-mupdf reserves for this.
 *
 * Usable from both kinds of translation unit: after "mupdf/fitz.h" in a C
 * source, or after "mupdf_shim.h" (the bitfield-free view Zig imports).
 */

#ifndef MUPDF_SHIM_CANCEL_H
#define MUPDF_SHIM_CANCEL_H

#include "mupdf/fitz.h"

#define MUPDF_SHIM_CANCEL_NONE 0
#define MUPDF_SHIM_CANCEL_ABORTED 1 /* someone called cancel */
#define MUPDF_SHIM_CANCEL_TIMEOUT 2 /* a deadline expired */

typedef struct mupdf_shim_cancel
{
    /* Passed to MuPDF. `abort` is set, from any thread, after `reason`. */
    fz_cookie cookie;
    /* MUPDF_SHIM_CANCEL_*: the source of truth. Set once per cancellation
     * (compare-and-swap from NONE), cleared only by the owner's reset. */
    int reason;
} mupdf_shim_cancel;

/* Attach (or with NULL detach) the cancel state of this context. The struct
 * must outlive every call made on the context while it is attached. */
void mupdf_shim_set_cancel(fz_context *ctx, mupdf_shim_cancel *cancel);

/* The attached cancel state, or NULL. */
mupdf_shim_cancel *mupdf_shim_get_cancel(fz_context *ctx);

/* The cookie to pass to a MuPDF run on this context, or NULL. */
fz_cookie *mupdf_shim_cookie(fz_context *ctx);

/* MUPDF_SHIM_CANCEL_* for this context (NONE when nothing is attached). */
int mupdf_shim_cancel_reason(fz_context *ctx);

/* Throws FZ_ERROR_ABORT if this context has been cancelled. Call inside
 * fz_try. */
void mupdf_shim_throw_if_cancelled(fz_context *ctx);

/* fz_run_page / fz_run_page_contents with the context's cookie; throw
 * FZ_ERROR_ABORT instead of returning if the context is cancelled before,
 * during or right after the run. Call inside fz_try. */
void mupdf_shim_run_page(fz_context *ctx, fz_page *page, fz_device *dev, fz_matrix ctm);
void mupdf_shim_run_page_contents(fz_context *ctx, fz_page *page, fz_device *dev, fz_matrix ctm);

#endif /* MUPDF_SHIM_CANCEL_H */
