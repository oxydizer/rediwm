# Phinger Neumorph — B3 release qualification

Status: **B3 Linux Debug and physical artwork qualification passed**; Nix and FreeBSD verification remain open.
Artwork authority: the owner-qualified four-theme archive, SHA-256
`87f23d87b14aba7de65f936ea7a21bf51061e69161031dc1d13cecef60be405a`.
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

## Corrected parity and visual qualification

The three native nominal-48 frames in the inverted dark-left theme
(`pointer`, `zoom-in`, `zoom-out`) were regenerated from the approved Xcursor
rasters and physically reviewed by the owner, who accepted the result.
The updated four-theme binary archive was committed as `5bbec276`, with
SHA-256 `87f23d87b14aba7de65f936ea7a21bf51061e69161031dc1d13cecef60be405a`.

`tests/neumorph_pixel_parity.py` now unconditionally requires all 176
native/Xcursor shape pairs to match, covering frame content, delay and hotspot
placement; differences of at most one 8-bit channel level are tolerated for
premultiplication rounding. There is no longer a known-exception list or
`--strict` mode. The owner's strict-parity trial and the subsequent full
Linux Debug qualification both passed.

## Reproducibility limit

The editable SVGs and generator are preserved. The approved *inverted
dark-left* vector source is not available, only the intermediate/compiled
raster. The current conversion utility therefore reproduces native pixel
frames *from Xcursor*, not the final raster from editable SVG. Binary ZIP and
PNG hashes can vary with compression implementations; the reproducibility
claim here concerns decoded pixel content, metadata, animation and hotspots.

## Linux qualification (Debug) — PASS reported by owner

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

## Remaining release gates

1. **PASS:** owner physically approved the three corrected native frames.
2. **PASS:** qualified archive is committed, checksum pinned, and parity
   exceptions removed.
3. **PASS:** owner reports full Linux Debug qualification of rebased branch
   `789108c6` using the command above.
4. **PENDING:** native Nix package build and install checks; the derivation now
   explicitly supplies `xz`, verifies all four themes and lists asset licenses.
5. **PENDING:** native FreeBSD installation and session verification.
6. **DISCLOSED LIMIT:** the editable inverted dark-left SVG source is absent.
   Raster-to-native conversion is reproducible, but full
   SVG-to-qualified-binary reproduction is not established.
7. **INTEGRATION:** the feature branch was rebased onto `master` and its
   Linux Debug integration suite passed. Merge into master still requires
   explicit approval.

The Linux/visual B3 deliverable is qualified. Nix and FreeBSD qualification
remain separate acceptance requirements.
