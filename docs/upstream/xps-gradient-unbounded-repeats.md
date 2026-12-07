# XPS: unbounded number of shadings (and int overflow) for Repeat/Reflect gradients

**Version:** MuPDF 1.28.6.
**File:** `source/xps/xps-gradient.c`, `xps_draw_linear_gradient()` and
`xps_draw_radial_gradient()`.
**Impact:** denial of service. A 1.3 KB XPS file makes MuPDF issue billions of
`fz_fill_shade()` calls from one brush: hours of CPU for text extraction, and
memory exhaustion as well where the device keeps what it is given (display
list, or the draw device under PyMuPDF). The loop does not look at
`fz_cookie.abort`.

## Reproducer

A path 2e9 units wide, filled with a repeating gradient whose vector is 1 unit
long:

```xml
<FixedPage xmlns="http://schemas.microsoft.com/xps/2005/06" Width="200" Height="100" xml:lang="en">
  <Path Data="M 0,0 L 2e9,0 2e9,100 Z"><Path.Fill>
    <LinearGradientBrush StartPoint="0,0" EndPoint="1,0" MappingMode="Absolute" SpreadMethod="Repeat">
      <LinearGradientBrush.GradientStops>
        <GradientStop Color="#FF0000" Offset="0"/><GradientStop Color="#0000FF" Offset="1"/>
      </LinearGradientBrush.GradientStops>
    </LinearGradientBrush>
  </Path.Fill></Path>
</FixedPage>
```

Complete file: `tests/fixtures/malformed_xps_gradient_repeats.xps`. The same
happens with a small path and a brush `Transform` that shrinks the gradient,
and with `RadialGradientBrush`.

## Cause

For `SpreadMethod` Repeat and Reflect the gradient is drawn once per repeat
needed to cover the filled area, and both the area and the gradient vector
come from the document:

```c
k = ((area.x0 - p1.x) * x + (area.y0 - p1.y) * y) / (x * x + y * y);
mi = floorf(k); ma = ceilf(k);
...
for (i = mi; i < ma; i++)
	xps_draw_one_linear_gradient(ctx, doc, ctm, stops, count, 0, x0 + i * dx, ...);
```

`mi` and `ma` are `int`: with a larger area the float-to-int conversions are
undefined behaviour. The radial version does the same with
`ceilf(hypotf(...) / xrad)`.

## Fix

Compute the range in floats, and draw the gradient once without repeating
(as for `Pad`) when the range is out of bounds: more than 10000 repeats, or
repeat numbers too large for an `int`. Also stop the loops when the cookie
asks for an abort, as `xps_parse_element()` does.

Full patch: `patches/mupdf/0003-xps-gradient-unbounded-repeats.patch`.
Gradients that repeat up to 10000 times across the filled area are drawn as
before. The limit is a judgement call: at 10000 repeats over a page each one
is a fraction of a pixel.
