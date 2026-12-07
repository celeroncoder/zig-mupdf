# Stroker: dashing never finishes for very long or very squashed segments (PDF too)

**Version:** MuPDF 1.28.6.
**File:** `source/fitz/draw-path.c`, `fz_dash_lineto()`.
**Impact:** denial of service when *rendering*. A valid PDF of about 500
bytes keeps the draw device inside one `fz_stroke_path()` call for hours or
for ever, the second variant with unbounded memory growth.
`fz_cookie.abort` is not looked at there. Text extraction is not affected.
Every format reaches this code; the reproducers are PDFs.

There are three ways in.

## 1. A segment that leaves the page by a huge distance

```
[198 198] 0 d 1 w 0 0 m 0 9000000000000000000 l S
```

File: `tests/fixtures/slow/stroke_dash_huge_line.pdf`
(`scripts/repro/make_rasteriser_stall_fixtures.py`). A `cm` that scales the
page up gets the same from small numbers.

The part of the segment beyond the visible area is not walked dash by dash;
its length is reduced modulo the dash period instead:

```c
tail += s->phase;
n = trunc(tail/s->dash_total);
tail -= n*s->dash_total;
...
while (tail > s->dash_list[s->offset])
{
	tail -= s->dash_list[s->offset];
	...
}
```

In `float`, `n*s->dash_total` is only accurate to the precision of `tail`. At
9e18 that is about 1e12, so up to 1e12 / 396, some 2.7e9, whole periods are
left over, and the `while` loop then takes them off one dash at a time. At
1e30 it is 1e20 iterations. The same code appears earlier in the function for
`used` (the part before the visible area).

Note: PyMuPDF 2.2 renders this file without delay. It draws through a display
list, and the path does not reach the dasher in the same form. Running the
page straight into a draw device (`fz_run_page` on `fz_new_draw_device`, as
`fz_new_pixmap_from_page` does) shows the problem.

## 2. A transform that squashes one axis

```
0.000000001 0 0 1 0 0 cm [1 1] 0 d 1 w 0 50 m 100000000000 50 l S
```

File: `tests/fixtures/slow/stroke_dash_squashed_axis.pdf`.

`do_flatten_stroke()` only dashes when the pattern is coarse enough, but it
measures that with the largest expansion of the transform:

```c
max_expand = fz_matrix_max_expansion(ctm);
if (s.dash_total >= 0.01f && s.dash_total * max_expand >= 0.5f)
```

Here the line runs along the axis that is scaled by 1e-9. The visible part of
it is 2e11 units long in user space, so the main loop of `fz_dash_lineto()`,

```c
while (total - used > s->dash_list[s->offset] - s->phase)
{
	used += s->dash_list[s->offset] - s->phase;
	...
```

draws 1e11 dashes of a billionth of a pixel each, adding edges to the
rasterizer for every one. And once `used` passes 2^24 dash lengths, adding one
more no longer changes it, so the loop cannot end at all.

## 3. Lengths that are not finite, or dashes that are negative

XPS passes numbers to the stroker that PDF does not: a transform with an
infinite component (`RenderTransform="-Infinity,0,0,1,0,0"`), or a negative
entry in `StrokeDashArray`. The loops above compare and subtract floats on the
assumption that every step makes progress; with an infinite `total` and a
finite dash, none does. Reproducer: the page in the test "a dashed stroke
whose lengths are not finite still ends" in `src/cancel_test.zig`.

## Fix

1. After each inexact reduction, if more than two periods are left, reduce
   again with `fmodf()`, which is exact.
2. If the visible part of a segment holds more than 65536 dash periods, draw
   the whole periods as a solid line (which is what is done when the pattern
   is too fine in every direction) and dash only the remainder.
3. Give each of the three loops an iteration budget equal to the most it can
   need after 1 and 2 (twice the dash list for the reductions, 65537 periods
   for the walk), so that they end whatever the numbers are.

Full patch: `patches/mupdf/0005-stroke-dash-huge-lengths.patch`. None of
the changes is reached by segments with fewer than 65536 dash periods on screen
and off-screen lengths the subtraction handles exactly; a page with ordinary
dashes, an odd dash list on a curve and dashed round joins renders to the same
pixels with and without the patch (`src/cancel_test.zig`, "ordinary dashes and
round joins are drawn as before").
