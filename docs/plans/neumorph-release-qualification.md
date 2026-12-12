# Phinger Neumorph — B3 release qualification

Status: **B3 implementation committed, release qualification pending**.
Artwork authority: the owner-qualified four-theme archive, SHA-256
`4c5b0a461ca154d96f0f404d2304a4ec3fc19834259994cb7579acdb8170afd7`.
Do not silently replace artwork or merge into master.

## Completed implementation

- Four hybrid cursor themes, license text and `NOTICE` installed by
  `build/data.zig`. Xcursor symlink aliases are preserved.
- Archive SHA-256 and installed inventory checked by
  `tests/neumorph_install.py`.
- The six preserved source/intermediate inputs verified by
  `tests/neumorph_sources.py`, including inner SHA-256 manifest and SVG
  inventory. Preserved outer ZIP SHA-256:
  `cd8d2952245f07b586a838e4a86ce5a11ae51ea093a1541f98bba8cfea187c5c`.
- `tools/neumorph/xcursor_to_hyprcursor.py` deterministically derives native
  frame pixels and metadata from the Xcursor raster and an existing Hyprcursor
  metadata reference, without changing the bundled files. The light-theme
  reconstruction has been checked for 44 archives and 826 frames.
- Nix build explicitly supplies `xz` for GNU tar and checks all four
  installed themes. Cursor CC BY-SA and bundled font OFL are declared in
  Nix license metadata.
- Debian packaging copies the complete built `share/` directory, including
  cursor files. Release-tarball assembly uses the built installation tree.
- GNU tar and FreeBSD bsdtar both support `-J` for xz extraction, but a
  native FreeBSD installation run has not been performed.

## Known divergence: inverted dark-left, nominal 48px

At nominal 48px, three compiled native PNG frames differ from their Xcursor
companions: `pointer`, `zoom-in` and `zoom-out`. All 826 frames in each of
the other three variants matched their companions in an independent pixel
comparison; the inverted variant matched on all other frames.

`tests/neumorph_pixel_parity.py` checks 44 shapes per theme, PNG pixel content,
frame delays and hotspot placement. The normal audit reports the three known
exceptions and rejects any new differences. `--strict` fails until the
existing exceptions are resolved.

A reversible three-archive overlay has been generated from the approved
Xcursor rasters. The three updated PNGs are the *only* changed ZIP entries;
the patched inverted variant then passed all 826 parity frame checks in the
offline test. **Do not import this overlay into the bundled binary archive
until the owner physically qualifies its cursor appearance.**

## Reproducibility limit

The editable SVGs and generator are preserved. The approved *inverted
dark-left* vector source is not available, only the intermediate/compiled
raster. The current conversion utility therefore reproduces native pixel
frames *from Xcursor*, not the final raster from editable SVG. Binary ZIP and
PNG hashes can vary with compression implementations; the reproducibility
claim here concerns decoded pixel content, metadata, animation and hotspots.

## Linux qualification (Debug)

```sh
cd ~/Projects/rediwm-neumorph-cursors &&
git pull --ff-only &&
git diff --check origin/master...HEAD &&
zig build &&
python3 tests/neumorph_install.py &&
python3 tests/neumorph_sources.py &&
python3 tests/neumorph_pixel_parity.py &&
zig build test --summary all &&
REDIWM_TEST_RENDERER=gles2 python3 tests/appearance_cursors.py &&
REDIWM_TEST_RENDERER=gles2 python3 tests/cursor_shape.py &&
python3 tests/cursor_handedness.py
```

The pixel audit needs NumPy and Pillow **for development tests only**. Neither
package is required at runtime.

## Release gates

1. Owner verifies the three corrected nominal-48 native frames in a physical
   Hyprcursor session and approves updating the qualified binary archive.
2. Replace the archive and its pinned hash only after physical approval;
   remove the known-exception allowance and pass `--strict`.
3. Run the full Linux Debug command above, including native theme discovery
   without manually installed user themes. Do not use ReleaseSafe as the
   initial Debug qualification.
4. Verify Nix packaging output and metadata through its native build checks.
5. FreeBSD install-path and xz extraction checks must run on FreeBSD; do not
   claim native FreeBSD runtime qualification from a Linux build.
6. Accurately disclose the absence of the inverted editable SVG source in PR
   and release notes, unless a verified source reconstruction is added.

Unresolved work is not merge-ready. Keep the branch isolated until gates
are satisfied or the owner explicitly changes the release criteria.
