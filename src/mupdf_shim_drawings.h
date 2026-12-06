/**
 * MuPDF shim: vector-graphics ("line art") presence checks.
 *
 * Same contract as mupdf_shim.h: everything runs inside fz_try/fz_catch, so
 * no MuPDF longjmp crosses the Zig boundary.
 *
 * These mirror PyMuPDF's `Page.get_drawings()` (extended=False) without
 * building its path dictionaries:
 *
 *   mupdf_shim_page_has_drawings   == bool(page.get_drawings())
 *   mupdf_shim_page_count_drawings == len(page.get_drawings())
 *
 * Kept in its own header/source pair so feature work in the other shims does
 * not collide with it.
 */

#ifndef MUPDF_SHIM_DRAWINGS_H
#define MUPDF_SHIM_DRAWINGS_H

#include "mupdf_shim.h"

/* 1 if the page (contents, annotations and widgets) fills or strokes at least
 * one non-empty path, 0 if not, -1 if MuPDF failed before one was found.
 * Stops interpreting the page at the first path. */
int mupdf_shim_page_has_drawings(fz_context *ctx, fz_page *page);

/* Number of entries PyMuPDF's get_drawings() would return (a stroke that
 * repeats the preceding fill's path merges into it, as in PyMuPDF), or -1 if
 * MuPDF failed. Runs the whole page. */
long long mupdf_shim_page_count_drawings(fz_context *ctx, fz_page *page);

#endif /* MUPDF_SHIM_DRAWINGS_H */
