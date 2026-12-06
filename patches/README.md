# Patches to the vendored MuPDF

`.context/mupdf` is a plain upstream checkout (a git submodule pinned to a
release tag). Fixes that upstream has not released yet live here as unified
diffs and are applied at build time, so the submodule is never modified and a
`git submodule update` cannot lose them.

| Patch | File | What it fixes | Upstream |
|-------|------|---------------|----------|
| `mupdf/0001-xps-closepath-number-infinite-loop.patch` | `source/xps/xps-path.c` | Infinite loop in `xps_parse_abbreviated_geometry()` when a number follows a close-path command (`Data="Z 10,10 ..."`). A 1.2 KB XPS pins a CPU forever. | Not reported yet: `docs/upstream/xps-closepath-infinite-loop.md` is the ready-to-file report. |

## How they are applied

`build.zig` calls `addPatchedMupdfSource()` for each patched file. That runs
`tools/apply_patch.zig` (built for the host, no external `patch` program) on
the upstream file and compiles the patched copy from the build cache instead of
the original.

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
file's entry in its source list, a row in the table above, a regression test,
and a report under `docs/upstream/`.

## Dropping a patch

When the submodule moves to a MuPDF release that contains the fix: delete the
patch file, put the source file back into its list in `build.zig`, and remove
the row above. Keep the regression test.
