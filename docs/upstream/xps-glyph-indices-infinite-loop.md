# XPS: infinite loop and unbounded memory in xps_parse_glyphs_imp() on unparsable Indices

**Version:** MuPDF 1.28.6.
**File:** `source/xps/xps-glyphs.c`, `xps_parse_glyphs_imp()`.
**Impact:** denial of service by CPU and by memory. A 1.3 KB XPS file loops
for ever in any call that interprets the page, and every pass appends a glyph
to an `fz_text`, so the process grows until it is killed. `fz_cookie.abort`
does not stop it.

## Reproducer

A `Glyphs` element whose `Indices` attribute has a character that is not part
of the glyph index syntax (a digit, `(`, `,` or `;`):

```xml
<FixedPage xmlns="http://schemas.microsoft.com/xps/2005/06" Width="200" Height="100" xml:lang="en">
  <Glyphs FontUri="/font.ttf" FontRenderingEmSize="12" OriginX="10" OriginY="20"
          UnicodeString="A" Indices="x" Fill="#000000"/>
</FixedPage>
```

The font part does not need to exist (MuPDF falls back to Times). Complete
file: `tests/fixtures/malformed_xps_glyph_indices_loop.xps`, written by
`scripts/repro/make_xps_hang_fixtures.py`. Run it with a memory limit.

## Cause

The outer loop runs while there are characters left in `UnicodeString` or in
`Indices`:

```c
while ((us && un > 0) || (is && *is))
```

Each helper that reads from `is` (`xps_parse_cluster_mapping`,
`xps_parse_glyph_index`, `xps_parse_glyph_metrics`) only advances over what it
recognises, and the loop itself only steps over a `;`:

```c
is = xps_parse_glyph_metrics(is, &advance, &u_offset, &v_offset, bidi_level);
if (*is == ';')
	is ++;
```

At any other character, `is` stays where it is, `*is` stays non-zero, and the
loop continues for ever, calling `fz_show_glyph()` each time round.

## Fix

After the metrics, anything that is not the end of the entry cannot be
consumed by a later pass either, so skip to the next `;`:

```diff
 					is = xps_parse_glyph_metrics(is, &advance, &u_offset, &v_offset, bidi_level);
+					if (*is && *is != ';')
+					{
+						fz_warn(ctx, "ignoring invalid data in glyph indices");
+						while (*is && *is != ';')
+							is ++;
+					}
 					if (*is == ';')
 						is ++;
```

Full patch: `patches/mupdf/0002-xps-glyph-indices-infinite-loop.patch`. Valid
indices are parsed as before; with the patch the file above yields the text
"A".
