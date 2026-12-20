# Native Hyprcursor support

The proposed Zig loader reads the original theme at runtime and feeds cursor
buffers directly to wlroots. A standalone feasibility check used
`libhyprcursor` 0.1.14 to read an animated SVG cursor at 24 and 36 pixels.
Both frames, their pixels, hotspots and delays survived an Xcursor round trip.

## User-facing behavior

* An installed Hyprcursor theme appears in **Settings → Appearance → Cursor
  theme** alongside the existing Xcursor themes. Selecting it updates the
  shell and Wayland clients that use `wp_cursor_shape_v1` live. The selection
  persists across restart. Use the manifest name as the label and the
  directory name as the ID. Make the format visible in the picker when labels
  could be confused.
* Add optional `[input] hyprcursor_theme` for the Hyprcursor directory ID.
  Keep `[input] cursor_theme` as the Xcursor companion and use the existing
  `cursor_size` for both. Selecting Hyprcursor keeps the current companion.
  Selecting an Xcursor theme or System default clears `hyprcursor_theme` and
  saves the Xcursor choice in a single config write. An absent or empty
  `hyprcursor_theme` uses the existing Xcursor path. Theme packs continue to
  set the Xcursor choice through `cursor_theme`.
* The companion supplies missing shapes and the default image for an invalid
  or missing native theme. Xwayland and clients drawing their own cursors use
  the companion through the existing Xcursor plumbing. For a matching cursor
  across these clients, pair the Hyprcursor theme with its Xcursor edition in
  `cursor_theme`. [Hyprcursor client compatibility](https://wiki.hypr.land/hypr-ecosystem/user/hyprcursor/#important-notes)

An installation with both editions could use this configuration.

```toml
[input]
hyprcursor_theme = "my-theme-hyprcursor"
cursor_theme = "my-theme-xcursor"
cursor_size = 32
```

## 1. Read the packed theme

* Extend [`cursor_theme.zig`](../../src/cursor_theme.zig) to discover themes
  with `manifest.hl` or `manifest.toml`. Use the same resolver for the picker
  and runtime. Search the user and system icon directories, including
  `$XDG_DATA_HOME/icons`, `~/.icons` and each `$XDG_DATA_DIRS` entry's `icons`
  directory, using XDG defaults where applicable. Reuse RediWM's installed
  icon root. Resolve duplicate directory IDs by search order within each
  format. Keep explicit `XCURSOR_PATH` handling for Xcursor discovery.
* Parse each manifest and its per-shape metadata into one model. Support the
  `.hl` assignment syntax used by themes and the corresponding TOML
  `[General]` keys. Cover repeated and delimited definitions, PNG size groups,
  animation delays, overrides, fractional hotspots, `nominal_size` and the
  `none`, `nearest` and `bilinear` resize modes. Prefer `.hl` when both
  metadata files are present, as upstream does. The runtime input is the
  packed theme directory with `.hlc` archives. Use Hyprcursor v0.1.14 as the
  compatibility reference. [Theme format](https://github.com/hyprwm/hyprcursor/blob/main/docs/MAKING_THEMES.md) · [Metadata parser](https://github.com/hyprwm/hyprcursor/blob/v0.1.14/libhyprcursor/meta.cpp) · [Reference release](https://github.com/hyprwm/hyprcursor/releases/tag/v0.1.14)
* Read ZIP members directly into bounded memory. Start with `std.zip` and
  verify its member-read behavior with archives produced by `hyprcursor-util`.
  Require safe relative manifest paths that resolve inside the theme and
  regular archive files. Reject ambiguous member names and inconsistent ZIP
  records. Cap archive size, entry count, inflated bytes, decoded dimensions
  and cache bytes with named limits. Validate lengths and checksums before
  passing payloads to the image stack. A rejected shape can use its Xcursor
  equivalent. A failed manifest or a theme with no usable shapes uses the
  companion throughout. [Upstream packed-theme loader](https://github.com/hyprwm/hyprcursor/blob/main/libhyprcursor/hyprcursor.cpp)
* Keep the Zig parser independent of the compositor and Settings. Use the
  upstream tool for reference fixtures during development. Production uses
  the Zig standard library and RediWM's shared Cairo, PNG and resvg
  infrastructure.

## 2. Render and resolve shapes

* Resolve names and `define_override` entries to stable shape IDs. Honor
  aliases such as `default` backed by `left_ptr`. Try the requested shape in
  Hyprcursor, then the same shape in the Xcursor companion. If that fails, use
  the default cursor through existing RediWM policy. Preserve `progress`
  launch feedback wherever either theme supplies it.
* Compute the requested pixel size by rounding the configured logical size
  times output scale divided by the shape's `nominal_size`. Render SVG at
  that pixel size through [`ui/svg.zig`](../../src/ui/svg.zig), the same
  renderer as [`cursor_theme_gen.zig`](../../src/cursor_theme_gen.zig).
  Decode PNG through the shared image path with coverage for indexed and
  alpha PNGs. Select and resample PNG size groups according to the theme's
  resize mode. Preserve frame order, frame delays and hotspot placement.
  Compare PNG size selection and hotspot rounding with upstream, particularly
  around fractional scales. [Upstream rasterization](https://github.com/hyprwm/hyprcursor/blob/main/libhyprcursor/hyprcursor.cpp)
* Cache immutable premultiplied ARGB buffers by theme generation, resolved
  shape and raster size. Use wlroots buffer ownership so a displayed frame
  remains valid through cache eviction or a theme change. Prepare the default
  frame before activating a new theme. Keep decode and archive reads out of
  pointer motion. Render uncached shapes on demand outside that path, serving
  the companion in the meantime. Apply a completed shape only if the same
  theme, name and target scale are still active.

## 3. Wire into input and Settings

* Centralize named-cursor availability and display in
  [`input/cursor.zig`](../../src/input/cursor.zig). Route shell cursors and
  [`requestSetShape`](../../src/input/devices.zig) through the same resolver.
  Preserve serial, focus, grab and lock checks. Route pointer and tablet
  requests for client surfaces and hidden cursors through the same cursor
  ownership transitions so an old animation cannot take over again.
* Present with `wlr.Cursor.setBuffer` and pass the hotspot in logical
  coordinates. Use the raster for the output containing the pointer hotspot.
  Refresh it after motion or a warp across a scale boundary and after output
  scale, layout or hotplug changes, including when the pointer is stationary.
  Keep the same animation phase across scale changes. wlroots scales that
  buffer if the cursor overlaps a neighboring output. [wlroots cursor API](https://wlroots.pages.freedesktop.org/wlroots/wlr/types/wlr_cursor.h.html)
* Use one Wayland event-loop timer for the active animation, armed for its
  next frame. Disarm it for static frames, a startup cursor hold, hidden or
  client-owned cursors, theme replacement and teardown. Recheck ownership
  before applying a frame. Keep presentation on the existing wlroots path
  for hardware and software cursors, including capture and output damage.
* Extend the existing [Appearance handler](../../src/control_center/sections/appearance_chrome.zig)
  and [config reload](../../src/config_runtime/apply.zig) to use one apply
  path. Prepare the selected theme before persisting it. If a picker choice
  fails to load, keep the last working selection and report the failure.
  For a missing or invalid theme from startup or an external config edit,
  display the companion and retain the requested ID so a later reload can
  recover it. A forced reload refreshes files even if the ID is unchanged.
  Keep the Xcursor values in the [child environment](../../src/Server.zig)
  and [Xwayland](../../src/Xwayland.zig). The greeter uses its existing cursor
  setup.

## Verification and completion

* Generate original fixtures for `.hl` and TOML and exercise packed SVG and
  PNG themes, aliases, non-unit nominal sizes, multi-frame shapes, missing
  shapes, malformed metadata and truncated or oversized members. Check frame
  count, dimensions, pixels, hotspot and delays against the v0.1.14 reference
  with `hyprcursor-util`-packed fixtures. Keep normal test runs self-contained.
* Extend [`appearance_cursors.py`](../../tests/appearance_cursors.py) for
  discovery, live switching, persistence, switching back to Xcursor and
  recovery from a missing theme. Extend [`cursor_shape.py`](../../tests/cursor_shape.py)
  for native shapes, Xcursor fallback and the named → surface → hidden
  transitions. Run `shell_cursors.py`, `client_cursor.py`,
  `launch_feedback.py`, `theme_packs.py`, `xwayland.py` and `greeter.py` for
  existing cursor behavior.
* Verify actual cursor pixels and click alignment at 1×, 1.5× and 2×, and test
  crossing between two differently scaled outputs. Check scale changes and
  output removal with a stationary pointer, animation during theme reload,
  and idle behavior with a static or hidden cursor. Use a nested or headless
  cursor readback for the software path and a DRM session to check the
  hardware cursor, including the seam between monitors.
* Build Debug and ReleaseSafe and run `zig build test` plus the integration
  tests above. Check the FreeBSD build for the archive and image paths. Compare
  failures against an untouched HEAD worktree before attributing regressions.

## Estimate

| Area | Production lines |
| --- | ---: |
| Manifest and shape metadata | 180–280 |
| Bounded archive reads | 130–220 |
| Shape resolution, size selection and rasterization | 180–280 |
| Input, animation, output scale, config and Appearance | 260–420 |
| Total | 750–1,200 |

Budget another 200–400 lines for tests. A single-output static SVG prototype
is roughly 300–450 lines. Use it to verify the packed input, buffer lifetime
and hotspot before adding PNG variants, animation and the picker.
