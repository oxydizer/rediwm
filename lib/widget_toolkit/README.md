# RediWM widget toolkit (experimental)

This package starts with the dialog footer shared by RediWM applications and
shell panels. It computes action order, geometry, hit testing, and press
tracking. The host supplies the action IDs and order. The same layout drives
painting and input. The package does not read RediWM settings, load fonts or
icons, or link to a renderer or display server.

The segmented control module computes equal-width cells and maps pointer
positions to them. The caller owns selection, callbacks, labels, and styling.

The slider module maps pointer positions to values, captures magnetic stops,
snaps values to steps, and places flat and shaded thumbs. The host supplies
the dimensions and keeps painting, animation, and input dispatch.

For a numeric stepper, pass the widget bounds and button width to
`stepper.Layout.init`. Draw its `minus`, `label`, and `plus` rectangles. After
the host hit-tests the widget, use `targetAt` with the pointer x coordinate in
the same space as the bounds. If the buttons overlap, minus takes priority.
Use `stepper.changeBy` to clamp a signed delta to the value range. The host
owns key bindings, focus, formatting, and change notifications.

From this directory with the Zig version specified in `build.zig.zon`:

```sh
zig build test
zig build demo > footer-preview.svg
```

Open the SVG in a browser or image viewer. The example checks that the center
of each drawn button hits the same action. It does not open a Wayland window.

A consumer can add this directory as a Zig path dependency named
`widget_toolkit` and import the module of the same name:

```zig
const toolkit = b.dependency("widget_toolkit", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("widget_toolkit", toolkit.module("widget_toolkit"));
```

Use `@import("widget_toolkit")` for `Rect`, `Grid`, `dialog_footer`, and
`checkbox`. The checkbox API lays out the indicator, optional icon, and
label; it selects the mark and returns the next value for enabled controls.
The host handles input dispatch, focus, painting, and callbacks. Pin a revision:
the API is not stable. RediWM's existing `ui.widgets.dialog_footer` still
supplies the configured order preference and exposes the same footer types.

`MenuPage` takes a fixed row capacity, padding, row height, and separator
spacing. Set `first` to the first menu index and call `add` until a row
does not fit. The first row always fits on a nonempty-capacity page and
drops its leading separator. Draw with page-local `rowBox` indices.
`rowAt` returns the original menu index. The host handles paging and actions.

`splitter` supplies painted bounds, pointer hit testing, and clamped drag
math for vertical and horizontal pane dividers. The host paints the line
and supplies its colors. `axisFraction` maps a pointer position to a fraction
along an axis. Theme Editor uses it for color-picker drags.

The `toggle` module places an on/off switch thumb for flat and shaded
controls. The host supplies the track box and animation position; it keeps
its own colors, focus, timing, and reduced-motion policy.

`button.sampleProximity(box, x, y, clip)` measures pointer distance to the
visible part of a button in logical pixels. A fully clipped button returns
infinite distance. Coordinates stay relative to the original box.

`tooltip.Metrics` sizes a card from measured text width and line count. The
host supplies padding, line height, and rounding slack, wraps text using
`textWidth`, and paints each line in its `lineRect`.

`ScrollViewport` clamps an offset and reveals a content-relative interval.
The host owns the offset, input routing, and animation.

The `radio_list` module computes a tab stop, arrow navigation, and indicator
boxes. The host supplies enabled and selected flags and handles focus and painting.

`ProgressArc.fromFraction` clamps a fraction to 0–1; `fromPercent` accepts a
host-validated percentage. Both return null for an empty ring. The host
draws the track and owns styling and animation.

`ToolbarEnd(f32)` or `ToolbarEnd(f64)` packs controls from right to left.
Initialize `.right` to the inside edge. `take(width, gap)` returns the
control’s left edge and reserves the gap. The host chooses what fits and clips it.
