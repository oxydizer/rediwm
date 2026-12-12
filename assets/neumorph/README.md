# Bundled Phinger Neumorph cursor themes

The binary package `themes.tar.xz` is the owner-qualified hybrid cursor
set. RediWM installs it verbatim into `share/icons`. Do not regenerate the
bundle as part of an ordinary build: pixel parity, frame timings and hotspots
were qualified together on a physical desktop.

The four installed theme IDs are:

- `phinger-cursors-neumorph-light`
- `phinger-cursors-neumorph-dark`
- `phinger-cursors-neumorph-light-left`
- `phinger-neumorph-dark-left-inverted-hybrid` (owner-approved inverted relief)

Each theme ships its Xcursor data and symlink aliases, compiled Hyprcursor
`.hlc` data, `manifest.hl`, `index.theme`, and its own `LICENSE`.

## Attribution and licensing

Original Phinger cursor design: **Philipp Schaffrath (phisch)**,
[phinger-cursors](https://github.com/phisch/phinger-cursors).
Neumorphic shading, mirrored variants and inverted-relief adaptation are
modifications of that design. The assets are provided under
**Creative Commons Attribution-ShareAlike 4.0 International (CC BY-SA 4.0)**.
The complete license text accompanies every installed theme.

This repository currently vendors the *compiled hybrid outputs*, not the
complete editable Neumorph source archive. Preserve the separate editable
SVG sources and generator when preparing a source distribution; the tarball
alone is not a reproducible source build.

## Integrity

SHA-256 of `themes.tar.xz`:

```text
4c5b0a461ca154d96f0f404d2304a4ec3fc19834259994cb7579acdb8170afd7
```

After `zig build`, run `python3 tests/neumorph_install.py` to verify
the installed four-theme inventory, native archives, aliases and licenses.
