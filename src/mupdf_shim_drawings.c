/**
 * MuPDF shim: vector-graphics ("line art") presence checks
 * (see mupdf_shim_drawings.h).
 *
 * PyMuPDF's get_drawings() (extended=False) runs the page through its
 * "lineart" device (PyMuPDF src/extra.i, JM_new_lineart_device):
 *
 *  - Only fill_path and stroke_path produce entries. clip_path and
 *    clip_stroke_path return early unless extended=True, and groups, text
 *    (Type 3 glyph procedures included), images and shadings are never
 *    entries.
 *  - Each path is walked with fz_walk_path using only the four compulsory
 *    callbacks (moveto/lineto/curveto/closepath), building an item list. A
 *    path whose walk yields no items (only movetos, or closepaths that land
 *    on the subpath start) is dropped. Nothing else is filtered: invisible
 *    (alpha 0, white on white), zero-area, off-page and clipped-away paths
 *    all count.
 *  - A stroke whose item list equals that of the immediately preceding,
 *    not-yet-merged fill (e.g. the PDF `B` operator) merges into it as one
 *    "fs" entry.
 *  - The device leaves begin_tile, begin_mask and friends NULL, so tiling
 *    pattern cells and soft-mask contents are interpreted and their paths
 *    count.
 *
 * Which callbacks are non-NULL matters, not just what they do: the PDF
 * interpreter skips images entirely (and with them any soft mask, whose
 * paths PyMuPDF counts) when a device has no image callbacks, and only does
 * layer processing when it has begin/end_layer (pdf-op-run.c,
 * pdf_new_run_processor). So this device sets exactly the callbacks
 * PyMuPDF's lineart device sets, with no-ops where PyMuPDF does nothing
 * with clips off, and MuPDF interprets the page the same way and calls
 * fill_path/stroke_path with the same paths. The
 * walker below is a straight port of PyMuPDF's trace_* walker and its
 * jm_checkrect/jm_checkquad item rewriting, with the Python tuples replaced
 * by fixed-size structs, so item lists compare exactly as PyMuPDF's do.
 *
 * has-mode stores no items: the first item ends the run. It sets
 * cookie->abort and throws FZ_ERROR_ABORT, the same way MuPDF's own test
 * device stops interpretation. fz_run_page_contents swallows the abort and
 * the annotation/widget loops stop on the cookie. The throw unwinds
 * through fz_fill_path/fz_stroke_path, which disable the device, and is
 * caught here, so nothing reaches Zig.
 *
 * The cookie is the context's cancel cookie when one is attached
 * (mupdf_shim_cancel.h), so a caller's cancellation or deadline stops the
 * run too; otherwise a local one. A run that stopped without finding a path
 * was cancelled and fails. The device's own abort is taken back afterwards,
 * so finding a path does not cancel the caller's later calls.
 *
 * This file includes the real MuPDF headers, so it must not include the shim
 * headers (they replace mupdf/fitz/font.h with an opaque fz_font).
 */

#include "mupdf/fitz.h"

#include "mupdf_shim_cancel.h"

#include <string.h>

enum
{
    ITEM_LINE,  /* "l": p1, p2 */
    ITEM_CURVE, /* "c": p1, p2, p3, p4 */
    ITEM_RECT,  /* "re": rect, orientation */
    ITEM_QUAD,  /* "qu": ul, ur, ll, lr */
};

typedef struct
{
    int kind;
    int orientation;
    float v[8]; /* unused slots stay 0 so whole-struct field compares work */
} drawing_item;

typedef struct
{
    drawing_item *items;
    size_t len;
    size_t cap;
} item_list;

/* Type of the last entry appended to PyMuPDF's output list. */
enum
{
    LAST_NONE,
    LAST_FILL,  /* "f": a following identical stroke merges into it */
    LAST_OTHER, /* "s" or "fs" */
};

typedef struct
{
    fz_device super;

    int count_mode;
    fz_cookie *cookie;
    int found;       /* has-mode: a path with items was seen */
    long long count; /* count-mode: len(get_drawings()) so far */

    /* Walker state, as in PyMuPDF's jm_lineart_device. havemove is
     * deliberately not reset between paths (PyMuPDF does not either). */
    fz_matrix ctm;
    int is_fill;
    fz_point lastpoint;
    fz_point firstpoint;
    int havemove;
    int linecount;

    /* count-mode: items of the path being walked, and of the last "f" entry */
    item_list cur;
    item_list prev;
    int last;
} drawings_device;

static void found_path(fz_context *ctx, drawings_device *dev)
{
    dev->found = 1;
    if (dev->cookie)
        dev->cookie->abort = 1;
    fz_throw(ctx, FZ_ERROR_ABORT, "page has drawings; stopping interpretation");
}

static void push_item(fz_context *ctx, drawings_device *dev, const drawing_item *item)
{
    item_list *l = &dev->cur;

    if (!dev->count_mode)
        found_path(ctx, dev); /* does not return */

    if (l->len == l->cap)
    {
        size_t cap = l->cap ? l->cap * 2 : 32;
        l->items = fz_realloc_array(ctx, l->items, cap, drawing_item);
        l->cap = cap;
    }
    l->items[l->len++] = *item;
}

static drawing_item make_line(fz_point a, fz_point b)
{
    drawing_item it;
    memset(&it, 0, sizeof it);
    it.kind = ITEM_LINE;
    it.v[0] = a.x;
    it.v[1] = a.y;
    it.v[2] = b.x;
    it.v[3] = b.y;
    return it;
}

/* PyMuPDF jm_checkquad: do the last 4 lines form a closed polygon? */
static int check_quad(drawings_device *dev)
{
    item_list *l = &dev->cur;
    float f[8];
    fz_point lp = {0, 0};
    drawing_item q;
    size_t i, n = l->len;

    if (n < 4)
        return 0;
    for (i = 0; i < 4; i++)
    {
        const drawing_item *line = &l->items[n - 4 + i];
        f[i * 2] = line->v[0];
        f[i * 2 + 1] = line->v[1];
        lp.x = line->v[2];
        lp.y = line->v[3];
    }
    if (lp.x != f[0] || lp.y != f[1])
        return 0;

    dev->linecount = 0;
    memset(&q, 0, sizeof q);
    q.kind = ITEM_QUAD;
    /* fz_make_quad(f[0], f[1], f[6], f[7], f[2], f[3], f[4], f[5]) */
    q.v[0] = f[0];
    q.v[1] = f[1];
    q.v[2] = f[6];
    q.v[3] = f[7];
    q.v[4] = f[2];
    q.v[5] = f[3];
    q.v[6] = f[4];
    q.v[7] = f[5];
    l->items[n - 4] = q;
    l->len = n - 3;
    return 1;
}

/* PyMuPDF jm_checkrect: are the last 3 lines an axis-aligned rectangle? */
static int check_rect(drawings_device *dev)
{
    item_list *l = &dev->cur;
    fz_point ll, lr, ur, ul;
    drawing_item r;
    size_t n = l->len;

    dev->linecount = 0;
    if (n < 3)
        return 0;

    ll = fz_make_point(l->items[n - 3].v[0], l->items[n - 3].v[1]);
    lr = fz_make_point(l->items[n - 3].v[2], l->items[n - 3].v[3]);
    ur = fz_make_point(l->items[n - 1].v[0], l->items[n - 1].v[1]);
    ul = fz_make_point(l->items[n - 1].v[2], l->items[n - 1].v[3]);

    if (ll.y != lr.y || ll.x != ul.x || ur.y != ul.y || ur.x != lr.x)
        return 0;

    dev->lastpoint = ll;
    memset(&r, 0, sizeof r);
    r.kind = ITEM_RECT;
    if (ul.y < lr.y)
    {
        r.v[0] = ul.x;
        r.v[1] = ul.y;
        r.v[2] = lr.x;
        r.v[3] = lr.y;
        r.orientation = 1;
    }
    else
    {
        r.v[0] = ll.x;
        r.v[1] = ll.y;
        r.v[2] = ur.x;
        r.v[3] = ur.y;
        r.orientation = -1;
    }
    l->items[n - 3] = r;
    l->len = n - 2;
    return 1;
}

static void walk_moveto(fz_context *ctx, void *arg, float x, float y)
{
    drawings_device *dev = arg;
    dev->lastpoint = fz_transform_point(fz_make_point(x, y), dev->ctm);
    dev->firstpoint = dev->lastpoint;
    dev->havemove = 1;
    dev->linecount = 0;
}

static void walk_lineto(fz_context *ctx, void *arg, float x, float y)
{
    drawings_device *dev = arg;
    fz_point p1 = fz_transform_point(fz_make_point(x, y), dev->ctm);
    drawing_item it = make_line(dev->lastpoint, p1);

    dev->lastpoint = p1;
    push_item(ctx, dev, &it);
    dev->linecount += 1;
    if (dev->linecount == 4 && !dev->is_fill)
        check_quad(dev);
}

static void walk_curveto(fz_context *ctx, void *arg, float x1, float y1, float x2, float y2, float x3, float y3)
{
    drawings_device *dev = arg;
    fz_point p1 = fz_transform_point(fz_make_point(x1, y1), dev->ctm);
    fz_point p2 = fz_transform_point(fz_make_point(x2, y2), dev->ctm);
    fz_point p3 = fz_transform_point(fz_make_point(x3, y3), dev->ctm);
    drawing_item it;

    dev->linecount = 0;
    memset(&it, 0, sizeof it);
    it.kind = ITEM_CURVE;
    it.v[0] = dev->lastpoint.x;
    it.v[1] = dev->lastpoint.y;
    it.v[2] = p1.x;
    it.v[3] = p1.y;
    it.v[4] = p2.x;
    it.v[5] = p2.y;
    it.v[6] = p3.x;
    it.v[7] = p3.y;
    dev->lastpoint = p3;
    push_item(ctx, dev, &it);
}

static void walk_closepath(fz_context *ctx, void *arg)
{
    drawings_device *dev = arg;

    if (dev->linecount == 3 && check_rect(dev))
        return;
    dev->linecount = 0;
    if (dev->havemove)
    {
        /* != on purpose: a NaN start point yields an item, as in PyMuPDF */
        if (dev->firstpoint.x != dev->lastpoint.x || dev->firstpoint.y != dev->lastpoint.y)
        {
            drawing_item it = make_line(dev->lastpoint, dev->firstpoint);
            dev->lastpoint = dev->firstpoint;
            push_item(ctx, dev, &it);
        }
        dev->havemove = 0;
    }
}

static const fz_path_walker drawings_walker = {
    walk_moveto,
    walk_lineto,
    walk_curveto,
    walk_closepath,
};

static int items_equal(const item_list *a, const item_list *b)
{
    size_t i;
    int k;

    if (a->len != b->len)
        return 0;
    for (i = 0; i < a->len; i++)
    {
        const drawing_item *x = &a->items[i];
        const drawing_item *y = &b->items[i];
        if (x->kind != y->kind || x->orientation != y->orientation)
            return 0;
        for (k = 0; k < 8; k++)
            if (x->v[k] != y->v[k]) /* NaN never equal, like Python floats */
                return 0;
    }
    return 1;
}

/* Walk one path; in count-mode, add its entry the way jm_append_merge does. */
static void trace_path(fz_context *ctx, drawings_device *dev, const fz_path *path, fz_matrix ctm, int is_fill)
{
    dev->ctm = ctm;
    dev->is_fill = is_fill;
    dev->linecount = 0;
    dev->lastpoint = fz_make_point(0, 0);
    dev->firstpoint = fz_make_point(0, 0);
    dev->cur.len = 0;

    fz_walk_path(ctx, path, &drawings_walker, dev);

    if (dev->cur.len == 0)
        return; /* no items: PyMuPDF drops the path */

    if (!is_fill && dev->last == LAST_FILL && items_equal(&dev->prev, &dev->cur))
    {
        dev->last = LAST_OTHER; /* merged into the previous entry as "fs" */
        return;
    }

    dev->count++;
    if (is_fill)
    {
        item_list tmp = dev->prev;
        dev->prev = dev->cur;
        dev->cur = tmp;
        dev->last = LAST_FILL;
    }
    else
    {
        dev->last = LAST_OTHER;
    }
}

static void drawings_fill_path(fz_context *ctx, fz_device *dev_, const fz_path *path, int even_odd,
    fz_matrix ctm, fz_colorspace *colorspace, const float *color, float alpha, fz_color_params color_params)
{
    trace_path(ctx, (drawings_device *)dev_, path, ctm, 1);
}

static void drawings_stroke_path(fz_context *ctx, fz_device *dev_, const fz_path *path, const fz_stroke_state *stroke,
    fz_matrix ctm, fz_colorspace *colorspace, const float *color, float alpha, fz_color_params color_params)
{
    trace_path(ctx, (drawings_device *)dev_, path, ctm, 0);
}

/* No-ops for the callbacks PyMuPDF's lineart device sets but, with clips
 * off, does nothing with: they only need to be non-NULL (see top comment). */
static void noop_clip_path(fz_context *ctx, fz_device *dev, const fz_path *path, int even_odd, fz_matrix ctm, fz_rect scissor) {}
static void noop_clip_stroke_path(fz_context *ctx, fz_device *dev, const fz_path *path, const fz_stroke_state *stroke, fz_matrix ctm, fz_rect scissor) {}
static void noop_fill_text(fz_context *ctx, fz_device *dev, const fz_text *text, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params cp) {}
static void noop_stroke_text(fz_context *ctx, fz_device *dev, const fz_text *text, const fz_stroke_state *stroke, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params cp) {}
static void noop_clip_text(fz_context *ctx, fz_device *dev, const fz_text *text, fz_matrix ctm, fz_rect scissor) {}
static void noop_clip_stroke_text(fz_context *ctx, fz_device *dev, const fz_text *text, const fz_stroke_state *stroke, fz_matrix ctm, fz_rect scissor) {}
static void noop_ignore_text(fz_context *ctx, fz_device *dev, const fz_text *text, fz_matrix ctm) {}
static void noop_fill_shade(fz_context *ctx, fz_device *dev, fz_shade *shd, fz_matrix ctm, float alpha, fz_color_params cp) {}
static void noop_fill_image(fz_context *ctx, fz_device *dev, fz_image *img, fz_matrix ctm, float alpha, fz_color_params cp) {}
static void noop_fill_image_mask(fz_context *ctx, fz_device *dev, fz_image *img, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params cp) {}
static void noop_clip_image_mask(fz_context *ctx, fz_device *dev, fz_image *img, fz_matrix ctm, fz_rect scissor) {}
static void noop_pop_clip(fz_context *ctx, fz_device *dev) {}
static void noop_begin_group(fz_context *ctx, fz_device *dev, fz_rect area, fz_colorspace *cs, int isolated, int knockout, int blendmode, float alpha) {}
static void noop_end_group(fz_context *ctx, fz_device *dev) {}
static void noop_begin_layer(fz_context *ctx, fz_device *dev, const char *layer_name) {}
static void noop_end_layer(fz_context *ctx, fz_device *dev) {}

static void drawings_drop_device(fz_context *ctx, fz_device *dev_)
{
    drawings_device *dev = (drawings_device *)dev_;
    fz_free(ctx, dev->cur.items);
    fz_free(ctx, dev->prev.items);
    dev->cur.items = NULL;
    dev->prev.items = NULL;
}

/* Returns 0 and sets *out (found flag or count), or -1 on error. */
static int run_drawings_device(fz_context *ctx, fz_page *page, int count_mode, long long *out)
{
    drawings_device *dev = NULL;
    mupdf_shim_cancel *cancel;
    fz_cookie local_cookie;
    fz_cookie *cookie;
    int failed = 0;

    fz_var(dev);
    fz_var(failed);

    if (ctx == NULL || page == NULL)
        return -1;

    memset(&local_cookie, 0, sizeof local_cookie);
    cancel = mupdf_shim_get_cancel(ctx);
    cookie = cancel ? &cancel->cookie : &local_cookie;

    fz_try(ctx)
    {
        dev = fz_new_derived_device(ctx, drawings_device);
        /* Exactly the callback set of PyMuPDF's JM_new_lineart_device; the
         * rest (close_device, masks, tiles, structure, metatext,
         * render_flags, set_default_colorspaces) stays NULL like there. */
        dev->super.drop_device = drawings_drop_device;
        dev->super.fill_path = drawings_fill_path;
        dev->super.stroke_path = drawings_stroke_path;
        dev->super.clip_path = noop_clip_path;
        dev->super.clip_stroke_path = noop_clip_stroke_path;
        dev->super.fill_text = noop_fill_text;
        dev->super.stroke_text = noop_stroke_text;
        dev->super.clip_text = noop_clip_text;
        dev->super.clip_stroke_text = noop_clip_stroke_text;
        dev->super.ignore_text = noop_ignore_text;
        dev->super.fill_shade = noop_fill_shade;
        dev->super.fill_image = noop_fill_image;
        dev->super.fill_image_mask = noop_fill_image_mask;
        dev->super.clip_image_mask = noop_clip_image_mask;
        dev->super.pop_clip = noop_pop_clip;
        dev->super.begin_group = noop_begin_group;
        dev->super.end_group = noop_end_group;
        dev->super.begin_layer = noop_begin_layer;
        dev->super.end_layer = noop_end_layer;
        dev->count_mode = count_mode;
        dev->cookie = cookie;

        mupdf_shim_throw_if_cancelled(ctx);
        fz_run_page(ctx, page, &dev->super, fz_identity, cookie);
        /* Stopped by the caller rather than by a path: there is no answer. */
        if (!dev->found)
            mupdf_shim_throw_if_cancelled(ctx);
        fz_close_device(ctx, &dev->super);
    }
    fz_catch(ctx)
    {
        /* Backstop: fz_run_page normally swallows our FZ_ERROR_ABORT. If
         * anything still surfaces once a path was found, the answer is yes. */
        if (dev != NULL && dev->found)
            fz_ignore_error(ctx);
        else
            failed = 1;
    }

    /* found_path() set abort on the caller's cookie to end the run. Take it
     * back, unless the caller cancelled in the meantime: `reason` is set
     * before `abort`, so re-reading it after the clear cannot lose one. */
    if (cancel != NULL && dev != NULL && dev->found && !count_mode)
    {
        __atomic_store_n(&cancel->cookie.abort, 0, __ATOMIC_SEQ_CST);
        if (__atomic_load_n(&cancel->reason, __ATOMIC_SEQ_CST) != MUPDF_SHIM_CANCEL_NONE)
            __atomic_store_n(&cancel->cookie.abort, 1, __ATOMIC_SEQ_CST);
    }

    if (!failed)
        *out = count_mode ? dev->count : (long long)dev->found;
    fz_drop_device(ctx, dev != NULL ? &dev->super : NULL);
    return failed ? -1 : 0;
}

int mupdf_shim_page_has_drawings(fz_context *ctx, fz_page *page)
{
    long long found = 0;
    if (run_drawings_device(ctx, page, 0, &found) != 0)
        return -1;
    return found ? 1 : 0;
}

long long mupdf_shim_page_count_drawings(fz_context *ctx, fz_page *page)
{
    long long count = 0;
    if (run_drawings_device(ctx, page, 1, &count) != 0)
        return -1;
    return count;
}
