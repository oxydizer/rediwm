# RediWM widget toolkit (experimental)

This package starts with the dialog footer shared by RediWM applications and
shell panels. It computes action order, geometry, hit testing, and press
tracking. The host supplies the action IDs and order. The same layout drives
painting and input. The package does not read RediWM settings, load fonts or
icons, or link to a renderer or display server.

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

Use `@import("widget_toolkit")` for `Rect` and `dialog_footer`. Pin a revision:
the API is not stable. RediWM's existing `ui.widgets.dialog_footer` still
supplies the configured order preference and exposes the same footer types.

`ProgressArc.fromFraction` clamps a fraction to 0–1. `ProgressArc.fromPercent`
accepts a host-validated percentage. Both return null for an empty ring.
Draw the track separately and use `ProgressArc.start` and `arc.end` for the
clockwise foreground arc in radians. The host owns styling and animation.
