# XPS: infinite loop in xps_parse_abbreviated_geometry() on a number after close-path

**Version:** MuPDF 1.28.6.
**File:** `source/xps/xps-path.c`, `xps_parse_abbreviated_geometry()`.
**Impact:** denial of service. A 1.2 KB XPS file spins at 100% CPU for ever in
any call that interprets the page (rendering, text extraction, anything on
top of `fz_run_page`). `fz_cookie.abort` does not stop it.

## Reproducer

A `FixedPage` whose path data has a number straight after a close-path
command. One byte differs from a valid file (`M` became `Z`):

```xml
<FixedPage xmlns="http://schemas.microsoft.com/xps/2005/06" Width="200" Height="100" xml:lang="en">
  <Path Data="Z 10,10 L 190,10 190,90 10,90 Z" Fill="#FF0000"/>
</FixedPage>
```

Complete file: `tests/fixtures/malformed_xps_closepath_loop.xps`, written by
`scripts/repro/make_xps_hang_fixtures.py`.

Reproduced through the library (`fz_run_page()` into a text device and into a
draw device) and through PyMuPDF 2.2 (`page.get_text()`, `page.get_pixmap()`);
`mutool draw` and `mutool convert` run the same code. MuPDF prints
`warning: closepath with no current point` and does not return.

The shortest path data that does it is `Z 1`.

## Cause

The tokens are walked with an index `i`. A token that is a number means
"repeat the previous command", and in that case `i` is not advanced, because
the command's own case is expected to consume its operands:

```c
cmd = args[i][0];
if (cmd == '+' || cmd == '.' || cmd == '-' || (cmd >= '0' && cmd <= '9'))
	cmd = old; /* it's a number, repeat old command */
else
	i ++;
```

Every command case then advances `i` by its operand count, except close-path,
which has none:

```c
case 'Z':
case 'z':
	fz_closepath(ctx, path);
	break;
```

So with `old == 'Z'` and a number at `args[i]`, nothing ever moves `i`. The
function already has a guard for this pattern, `if (old == cmd) i++; /* avoid
infinite loop */`, but only on the `missing_args` and `default` paths.

## Fix

Skip a number that follows close-path, with a warning, in the place where the
repeat is decided:

```diff
 			cmd = args[i][0];
 			if (cmd == '+' || cmd == '.' || cmd == '-' || (cmd >= '0' && cmd <= '9'))
+			{
 				cmd = old; /* it's a number, repeat old command */
+				if (cmd == 'Z' || cmd == 'z')
+				{
+					/* closepath takes no arguments, so repeating it
+					 * would never consume the number: skip it. */
+					fz_warn(ctx, "ignoring number after closepath");
+					i ++;
+					continue;
+				}
+			}
 			else
 				i ++;
```

Full patch: `patches/mupdf/0001-xps-closepath-number-infinite-loop.patch`.
Valid path data is parsed exactly as before. With the patch the file above
renders (the remaining commands draw nothing, as they have no current point).
