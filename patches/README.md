# Patches to the vendored MuPDF

`.context/mupdf` is a plain upstream checkout (a git submodule pinned to a
release tag). Fixes that upstream has not released yet live here as unified
diffs and are applied at build time, so the submodule is never modified and a
`git submodule update` cannot lose them.

| Patch | File | What it fixes | Upstream report |
|-------|------|---------------|-----------------|
| `0001-xps-closepath-number-infinite-loop` | `source/xps/xps-path.c` | Infinite loop when a number follows a close-path command (`Data="Z 10,10 ..."`) | `docs/upstream/xps-closepath-infinite-loop.md` |
| `0002-xps-glyph-indices-infinite-loop` | `source/xps/xps-glyphs.c` | Infinite loop, with memory growth, on a character in `Indices` that the glyph-index syntax has no place for | `docs/upstream/xps-glyph-indices-infinite-loop.md` |
| `0003-xps-gradient-unbounded-repeats` | `source/xps/xps-gradient.c` | One shading drawn per repeat of a `Repeat`/`Reflect` gradient, billions if the document says so | `docs/upstream/xps-gradient-unbounded-repeats.md` |
| `0004-xps-tile-grid-overflow` | `source/xps/xps-tile.c` | Tile count overflows `int`, and 1e12 tiles are then drawn one by one | `docs/upstream/xps-tile-grid-overflow.md` |
| `0005-stroke-dash-huge-lengths` | `source/fitz/draw-path.c` | Rendering a dashed stroke never finishes when a segment is very long or the transform squashes one axis (valid PDFs too) | `docs/upstream/stroke-dash-huge-lengths.md` |
| `0006-stroke-round-arc-segment-cap` | `source/fitz/draw-path.c` | Round joins, caps and dots are flattened into billions of segments for a huge line width (valid PDFs too). Applies on top of 0005 | `docs/upstream/stroke-round-arc-segment-count.md` |

None of the reports has been filed yet; `docs/upstream/README.md` lists them
with their reproducers. Each patch has a regression test in
`src/cancel_test.zig` that an unpatched build does not survive (the tests are
skipped under `-Dmupdf-patches=false`).

## How they are applied

`build.zig` calls `addPatchedMupdfSource()` for each patched file, with the
list of its patches in order. That runs `tools/apply_patch.zig` (built for the
host, no external `patch` program) once per patch and compiles the result from
the build cache instead of the original, which is taken out of its source
list.

The applier is strict: every context and removed line must match. When a
submodule bump changes the patched code, or brings the fix, the build stops
with `hunk N of ... does not apply` rather than compiling something else.

`zig build -Dmupdf-patches=false` compiles the upstream files untouched. Use it
only to reproduce an upstream bug; `mupdf.build_options.mupdf_patches` tells
code which build it is in.

## Adding or refreshing a patch

```sh
cd .context/mupdf
$EDITOR source/xps/xps-path.c
git diff > ../../patches/mupdf/000N-short-name.patch   # one file per patch
git checkout source/xps/xps-path.c                     # leave the submodule clean
```

Then add an `addPatchedMupdfSource(...)` line in `build.zig` in place of the
file's entry in its source list (or add the patch to the file's existing
line: a second patch to the same file is a diff against the file with the
first one applied), a row in the table above, a regression test, and a report
under `docs/upstream/`.

## Dropping a patch

When the submodule moves to a MuPDF release that contains the fix: delete the
patch file, put the source file back into its list in `build.zig`, and remove
the row above. Keep the regression test.
