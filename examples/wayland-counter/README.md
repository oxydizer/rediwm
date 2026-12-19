# Toolkit Counter

An example for an app outside RediWM. It uses the public Wayland app kit to
open one window and draw one button. Click to increment the count, or use
Tab to focus the button and then Space or Enter. Holding a key does not
repeat the activation.

Build it here with Zig 0.17 and the
[Wayland client dependencies](../../docs/plans/widget-library.md#calculator-milestone):

```sh
zig build test
zig build
./zig-out/bin/toolkit-counter
```

The example's Zig package depends on RediWM using
`b.dependency("rediwm", .{ ..., .@"client-only" = true })`. This configures
the app kit without configuring the compositor or requesting libvterm.
It does not build or start RediWM. The binary runs in a Wayland session.

To try it as a separate project, copy this directory alongside the RediWM
checkout, change `../..` in its `build.zig.zon` to `../rediwm` (or the
checkout's actual name), then run the same commands from the copy. To ship
your own app, pin the dependency to a tested commit instead of a local path.
