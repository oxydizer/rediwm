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

## Next milestone

Use Calculator as the first standalone graphical consumer. RediWM already
exports an `app_kit` for external applications, but the current dependency
configures the parent RediWM build. The new package is a separate build entry
point, not a replacement for `app_kit`. Extract just the additional modules
Calculator needs. Document the exact renderer, font, and Wayland dependencies
at that boundary. Qualify keyboard focus and fractional scaling on RediWM and
another Wayland compositor before calling this milestone complete.

Keep shell icons, theme packs, and compositor policy outside the core. Keep
the existing rendering paths until there is evidence that a new shared
interface will help both. Do not promise API stability, custom widgets, or a
second repository as part of the first extraction.
