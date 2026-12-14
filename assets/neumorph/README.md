# Bundled Phinger Neumorph cursors

RediWM derives installed themes from `themes.tar.xz` in private build staging.
The installer crops zero padding from inverted Xcursor frames, compensates
hotspots and hardlinks identical payloads across bundled themes. Native
Hyprcursor archives remain byte-identical. This archive
is the owner-qualified four-theme hybrid package: Xcursor companions (including
symlink aliases), compiled native Hyprcursor archives and metadata. Do not
regenerate or replace this package during a normal build.

## Installed theme IDs

- `phinger-cursors-neumorph-light`
- `phinger-cursors-neumorph-dark`
- `phinger-cursors-neumorph-light-left`
- `phinger-neumorph-dark-left-inverted-hybrid` (approved inverted relief)

Each installed theme has `cursors/`, `hyprcursors/`, `index.theme`,
`manifest.hl`, `NOTICE` and `LICENSE`.

## Attribution and license

The original Phinger cursor artwork is by **Philipp Schaffrath (phisch)**:
https://github.com/phisch/phinger-cursors. The Neumorph variant modifies
the Phinger shapes with soft relief, alternate lighting and handedness. The
adapted artwork is distributed under **Creative Commons
Attribution-ShareAlike 4.0 International (CC BY-SA 4.0)**. The complete license
and attribution notices ship inside every installed theme. Preserve them when
redistributing extracted themes or derived artwork.

## Preserved source and intermediate assets

`sources.zip` includes the editable SVG artwork, source generators, scalable
variants, source-form Hyprcursor SVG themes, intermediate Xcursor assets and
the owner-approved inverted hybrid package. The archive contains an embedded
`SHA256SUMS` for every input. The original editable dark-left *inverted*
artwork is **not present**: its approved raster/hybrid output is preserved as
a binary input. Consequently, a full independent SVG-to-qualified-binary
reproduction **has not been established**. Do not claim that the current
package can be reproduced entirely from editable vectors.

The preserved generator uses Python, NumPy, lxml, Pillow, SciPy and
`rsvg-convert` for development. These are **not runtime dependencies** of
RediWM or the installed cursor themes. To install the precompiled package,
the build environment must provide Python 3 (standard library only) and `tar` with xz support (GNU tar and
FreeBSD bsdtar both support `-J`). The installed themes do not invoke Python,
image conversion tools or `tar`.

## Pinned hashes

`themes.tar.xz`:

```text
87f23d87b14aba7de65f936ea7a21bf51061e69161031dc1d13cecef60be405a
```

`sources.zip`:

```text
cd8d2952245f07b586a838e4a86ce5a11ae51ea093a1541f98bba8cfea187c5c
```

## Regressions and release limits

- `python3 tests/neumorph_install.py` verifies the installed four-theme
  inventory, symlink aliases, compiled archives, licenses, binary hash,
  zero remaining crop potential and hardlink preservation through session installation.
- `python3 tests/cursor_baseline_parity.py BASELINE_ICONS OPTIMIZED_ICONS`
  verifies exact hotspot-relative pixel and timing parity for all eight themes,
  plus unchanged native archives, metadata and aliases.
- `python3 tests/neumorph_sources.py` verifies the preserved inputs,
  embedded SHA-256 manifest and editable artwork inventory.
- `python3 tests/neumorph_pixel_parity.py` checks native PNG pixels against
  the premultiplied Xcursor baseline (development tools NumPy + Pillow).
  Every invocation requires parity; no exception mode remains.

The three nominal-48 inverted dark-left native frames (`pointer`,
`zoom-in`, `zoom-out`) were corrected after physical approval. The qualified
archive was updated to SHA-256
`87f23d87b14aba7de65f936ea7a21bf51061e69161031dc1d13cecef60be405a`.
All 176 shape pairs pass the unconditional pixel-parity audit, allowing
at most one 8-bit channel level of rounding difference.

Linux build and desktop qualification have been performed; the FreeBSD
`tar -J` interface is documented but a native FreeBSD build, installation
and cursor session have **not** been qualified for this branch.
