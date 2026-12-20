# RediWM widget toolkit extraction

## First milestone

Prove that a shipping widget can build and run outside the compositor. Keep
the package in this repository. Keep its public API experimental.

`lib/widget_toolkit` owns the existing dialog footer layout and press model.
RediWM imports the same implementation. The compatibility API in
`ui.widgets.dialog_footer` keeps the process-wide order preference on the
RediWM side. The standalone package takes the order from its caller instead.

The example renders the layout as SVG and checks hit testing. Its only
dependency is Zig. Existing footer unit tests run in the package and in
RediWM's unit test target. The package is a widget logic slice, not a new
renderer or a Wayland window host.

## Calculator milestone

The Calculator-only build uses the shipping Calculator source, Cairo widgets,
theme loader and Wayland window host. Its keypad takes its cell bounds from
the toolkit's uniform grid. It does not change the key order, shortcuts, or
arithmetic model. The compositor and Calculator can still build together
through the default build.

From the RediWM source checkout:

```sh
zig build -Dcalculator-only=true
zig build -Dcalculator-only=true test
zig-out/bin/rediwm-calculator
```

This build configures no compositor, uses no wlroots, and does not fetch
libvterm. It installs Calculator, its desktop entry, and its icon. It needs
Zig 0.17, pkg-config, the Wayland client and scanner development files,
wayland-protocols (with xdg-shell v7 and cursor shape v2; 1.44 works),
and the development files for Cairo, fontconfig, FreeType, HarfBuzz, librsvg
and libxkbcommon. It still uses the RediWM source tree for client code,
built-in theme defaults, fonts, icons and translations. It does not need an
installed RediWM or a RediWM compositor running.

Run it in a Wayland session. A compositor that does not supply server-side
decorations gets the existing client-drawn titlebar and resize handles.
The optional RediWM protocols do not prevent launch on other compositors.
With Weston installed, Nix CI also runs `python3 tests/wayland_client_smoke.py zig-out/bin/rediwm-calculator rediwm-calculator` to check the first buffer commit outside RediWM.
Check focus, typing, and fractional-scale presentation before declaring
interactive qualification complete.

Keep shell icons, theme packs, and compositor policy outside the core. Keep
the existing rendering paths until there is evidence that a new shared
interface will help both. Do not promise API stability, custom widgets, or a
second repository as part of the first extraction.


## External consumer

[Toolkit Counter](../../examples/wayland-counter/README.md) uses only the
public `app_kit` import from its own Zig build. Passing `client-only` to the
RediWM dependency exposes the window host, widgets and assets without
configuring the compositor or installing its programs. The counter checks
mouse activation, keyboard focus, and press cancellation through the same
button dispatcher used by the built-in apps.

## Shared UI inventory

At this milestone, `ui.widgets` exports 29 named modules.
`layout.WidgetKind` has 20 tree node types: 15 share names with those modules,
and five are tree primitives (rectangle, text, icon, image, container).
That is 34 distinct names across the two lists, not a count of every control
in RediWM. Some modules are helpers, and app-specific controls are outside
both lists.

The next extraction moves pane-divider geometry and drag math into
`widget_toolkit.splitter`. RediWM keeps the original theme colors, drawing,
and input dispatch. Files and the compositor still call the same divider API.
