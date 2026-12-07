/**
 * MuPDF shim: cooperative cancellation. See mupdf_shim_cancel.h.
 */

#include "mupdf/fitz.h"

#include "mupdf_shim_cancel.h"

void mupdf_shim_set_cancel(fz_context *ctx, mupdf_shim_cancel *cancel)
{
    fz_set_user_context(ctx, cancel);
}

mupdf_shim_cancel *mupdf_shim_get_cancel(fz_context *ctx)
{
    return (mupdf_shim_cancel *)fz_user_context(ctx);
}

fz_cookie *mupdf_shim_cookie(fz_context *ctx)
{
    mupdf_shim_cancel *cancel = mupdf_shim_get_cancel(ctx);
    return cancel ? &cancel->cookie : NULL;
}

/* `reason` is written by another thread; read it as one atomic load. */
static int load_reason(mupdf_shim_cancel *cancel)
{
    return __atomic_load_n(&cancel->reason, __ATOMIC_SEQ_CST);
}

int mupdf_shim_cancel_reason(fz_context *ctx)
{
    mupdf_shim_cancel *cancel = mupdf_shim_get_cancel(ctx);
    return cancel ? load_reason(cancel) : MUPDF_SHIM_CANCEL_NONE;
}

static void throw_if_cancelled(fz_context *ctx, mupdf_shim_cancel *cancel)
{
    switch (load_reason(cancel))
    {
    case MUPDF_SHIM_CANCEL_NONE:
        break;
    case MUPDF_SHIM_CANCEL_TIMEOUT:
        fz_throw(ctx, FZ_ERROR_ABORT, "processing deadline exceeded");
    default:
        fz_throw(ctx, FZ_ERROR_ABORT, "operation cancelled");
    }
}

void mupdf_shim_throw_if_cancelled(fz_context *ctx)
{
    mupdf_shim_cancel *cancel = mupdf_shim_get_cancel(ctx);
    if (cancel)
        throw_if_cancelled(ctx, cancel);
}

void mupdf_shim_run_page(fz_context *ctx, fz_page *page, fz_device *dev, fz_matrix ctm)
{
    mupdf_shim_cancel *cancel = mupdf_shim_get_cancel(ctx);
    if (cancel == NULL)
    {
        fz_run_page(ctx, page, dev, ctm, NULL);
        return;
    }
    throw_if_cancelled(ctx, cancel);
    fz_run_page(ctx, page, dev, ctm, &cancel->cookie);
    throw_if_cancelled(ctx, cancel);
}

void mupdf_shim_run_page_contents(fz_context *ctx, fz_page *page, fz_device *dev, fz_matrix ctm)
{
    mupdf_shim_cancel *cancel = mupdf_shim_get_cancel(ctx);
    if (cancel == NULL)
    {
        fz_run_page_contents(ctx, page, dev, ctm, NULL);
        return;
    }
    throw_if_cancelled(ctx, cancel);
    fz_run_page_contents(ctx, page, dev, ctm, &cancel->cookie);
    throw_if_cancelled(ctx, cancel);
}
