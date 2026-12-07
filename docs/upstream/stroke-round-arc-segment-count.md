# Stroker: round joins, caps and dots are flattened into billions of segments for a huge line width (PDF too)

**Version:** MuPDF 1.28.6.
**File:** `source/fitz/draw-path.c`: `fz_add_arc()`, `do_linecap()`,
`fz_add_line_dot()`.
**Impact:** denial of service when *rendering*. A valid PDF of about 500
bytes keeps the draw device inside one `fz_stroke_path()` call for a very long
time. `fz_cookie.abort` is not looked at there. Text extraction is not
affected. Every format reaches this code.

## Reproducer

```
9000000000000000000 w 1 j 0 0 m 100 50 l 200 0 l S
```

File: `tests/fixtures/slow/stroke_round_join_huge_width.pdf`
(`scripts/repro/make_rasteriser_stall_fixtures.py`). Round caps (`1 J`) do the
same through `do_linecap()`, and an XPS `StrokeThickness="6e25"` with
`StrokeLineJoin="Round"` is how it was found.

## Cause

The number of line segments used for an arc follows from the flatness and the
radius, which is half the line width:

```c
r = fabsf(s->linewidth);
theta = 2 * FZ_SQRT2 * sqrtf(s->flatness / r);
...
n = ceilf((th0 - th1) / theta);
```

so it grows with the square root of the line width, without limit: about 3e9
segments per join at a width of 9e18, each one an `fz_add_line()`. Beyond that
the conversion of the count to `int` overflows. `do_linecap()` and
`fz_add_line_dot()` compute their counts the same way.

## Fix

Cap the segment count of one arc at 16384 in all three places. The cap is
reached at a radius of about 1.6e7 pixels; beyond it the arc is only coarser
than the flatness asks for, by an amount that matters at that radius alone.

Full patch: `patches/mupdf/0006-stroke-round-arc-segment-cap.patch` (applies
on top of 0005, which touches the same file). Ordinary round joins and caps
render to the same pixels with and without it.
