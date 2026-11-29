# Building a RediWM app in another repository

`app_kit` is the module RediWM's own standalone apps are built from. Its
window host, theme loading and shared widgets are public build modules, so
an app can live in its own repository and still look and behave like the
built-in ones. The app is an ordinary Wayland client, so it needs nothing
from the compositor and runs elsewhere too (it draws its own titlebar when
the compositor doesn't decorate windows).

## What you get

`@import("app_kit")` provides:

| Declaration | What it is |
|---|---|
| `window.run(App, &app, init, options)` | One xdg-toplevel window: fractional scale, decorations, cursors, keyboard with dead keys and key repeat, live theme reloads, an idle-silent render loop |
| `window_buffer` | Reusable, release-tracked ARGB shm buffers for app surfaces |
| `settings`, `settings_watch` | The user's theme, icon pack and app settings, as Files and Calculator read them |
| `ui` | Widgets, layout, input dispatch, Cairo drawing with theme tokens, text, icons |
| `i18n`, `c` (libc, cairo, xkbcommon, …), `wayland`, `memory` | The modules those depend on |

The host drives an `App` you own. The fields and methods it needs are
listed at the top of `src/app_kit/window.zig`. `src/calculator/app.zig` is a
complete example. Set `dirty = true` to get a frame and `closed = true` to quit.
Optional declarations add a plain-text clipboard (`pasteText`), the App's own
descriptors and deadlines in the host's poll loop (`pollFds`, `pollReady`,
`timeoutMs`), a hook after live theme reloads (`themeChanged`) and partial
repaints (`frameDamage`: the `ui.repaint.Region` that changed since the last
frame; `render` then runs clipped to it plus what the recycled buffer missed,
and only that much is damaged). Without `frameDamage` every frame repaints
and damages the whole window. An `animating: bool` field, set while an
animation needs another frame, steps it on the compositor's frame callbacks
instead of a timer. The title is resent whenever `getTitle` changes.
RediTerm (`src/rediterm/app.zig`) uses all of them.

An App with text fields adds text-input-v3 composition (fcitx5, ibus) by
declaring `imeTarget`, `imePreedit` and `imeCommit`: the host enables the
seat's text input while `imeTarget` returns a caret box and content kind, and
hands the preedit (drawn by the App) and committed text back to it.
`imeTarget` returns null while composition must be off (a menu, no field,
an exiting session); the host also disables it on window deactivation.
RediTerm (`src/rediterm/app.zig`) implements them.

## Setting up the package

```sh
zig fetch --save=rediwm git+https://github.com/oxydizer/rediwm#<commit>
```

```zig
// build.zig
const rediwm = b.dependency("rediwm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("app_kit", rediwm.module("app_kit"));
```

```zig
// main.zig
const kit = @import("app_kit");

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ);
    var app: App = .{};
    defer app.deinit();
    try kit.window.run(App, &app, init, .{ .app_id = "my-app" });
}
```

## Things to know

- **Use the same Zig as RediWM** (`minimum_zig_version` in `build.zig.zon`).
- **Pin a commit.** The kit has no stable API yet. Widgets and theme tokens
  change with RediWM, so update the pin on purpose and rebuild.
- **System libraries:** building needs what RediWM's UI links (cairo,
  librsvg, freetype, harfbuzz, fontconfig, xkbcommon, wayland-client,
  wayland-cursor) and wayland-protocols. The rest of RediWM's build is
  configured but not compiled.
- **Translations:** `i18n.tr` looks up RediWM's catalog, so the app's own
  strings show untranslated.
- **Binary size:** the UI fonts are embedded, so a Debug build is ~40 MB.
