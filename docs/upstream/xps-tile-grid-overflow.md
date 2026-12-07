# XPS: int overflow of the tile count makes xps_parse_tiling_brush() draw 1e12 tiles one by one

**Version:** MuPDF 1.28.6.
**File:** `source/xps/xps-tile.c`, `xps_parse_tiling_brush()`.
**Impact:** denial of service. A 1.3 KB XPS file never finishes in any call
that interprets the page. The loop does not look at `fz_cookie.abort`.

## Reproducer

A 1e6 by 1e6 path filled with a 1 by 1 tile:

```xml
<FixedPage xmlns="http://schemas.microsoft.com/xps/2005/06" Width="200" Height="100" xml:lang="en">
  <Path Data="M 0,0 L 1000000,0 1000000,1000000 Z"><Path.Fill>
    <VisualBrush Viewbox="0,0,1,1" Viewport="0,0,1,1" TileMode="Tile"
                 ViewboxUnits="Absolute" ViewportUnits="Absolute">
      <VisualBrush.Visual><Path Data="M 0,0 L 1,0 1,1 Z" Fill="#FF0000"/></VisualBrush.Visual>
    </VisualBrush>
  </Path.Fill></Path>
</FixedPage>
```

Complete file: `tests/fixtures/malformed_xps_tile_grid_overflow.xps`.

## Cause

The tile grid that covers the filled area is computed in `int`s, and whether
to use the device's tiling is decided from their product:

```c
x0 = floorf(area.x0 / xstep);
y0 = floorf(area.y0 / ystep);
x1 = ceilf(area.x1 / xstep);
y1 = ceilf(area.y1 / ystep);

if (((x1 - x0) * (y1 - y0) > 1) && !(dev->hints & FZ_NO_TILING))
{
	fz_begin_tile(...); xps_paint_tiling_brush(...); fz_end_tile(...);
}
else
{
	for (y = y0; y < y1; y++)
		for (x = x0; x < x1; x++)
			xps_paint_tiling_brush(ctx, doc, ttm, viewbox, tile_mode, &c);
}
```

Here the grid is 1e6 by 1e6. The product, 1e12, overflows `int` (undefined
behaviour; in practice it wraps to a negative number), the test `> 1` fails,
and the `else` branch meant for "at most one tile" runs its double loop 1e12
times. With larger areas the float-to-int conversions overflow too. The same
branch is taken legitimately by devices that set `FZ_NO_TILING`, with no bound
on the count either.

## Fix

Keep the grid in floats until it is known to fit (row and column numbers
within 1e8), compute the tile count as a `double`, and refuse to draw more
than 2^20 tiles one at a time. The tile-by-tile loop also checks the cookie.

Full patch: `patches/mupdf/0004-xps-tile-grid-overflow.patch`. With it the
file above goes through `fz_begin_tile()` as intended and renders at once.
