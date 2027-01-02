# Building a RediWM app in another repository

`app_kit` is the module RediWM's own standalone apps are built from. Its
window host, theme loading and shared widgets are public build modules, so
an app can live in its own repository and still look and behave like the
built-in ones. The app is an ordinary Wayland client, so it needs nothing
from the compositor and runs elsewhere too (it draws its own titlebar when
the compositor doesn't decorate windows).

For INI settings, localized desktop entries and MIME associations, the
same package exports a standalone [key_file module](key-file.md).

## What you get

`@import("app_kit")` provides:

| Declaration | What it is |
|---|---|
| `window.run(App, &app, init, options)` | One xdg-toplevel window: fractional scale, decorations, cursors, keyboard with dead keys and key repeat, live theme reloads, an idle-silent render loop |
| `window_buffer` | Reusable, release-tracked ARGB shm buffers for app surfaces |
| `Outputs` | For an app with its own window code: the outputs it is on, and the scale and density to draw at |
| `state` | Resolve app-owned files under the RediWM XDG state directory and replace them atomically with mode 0600 |
| `settings`, `settings_watch` | The user's theme, icon pack and app settings, as Files and Calculator read them |
| `ui` | Widgets, layout, input dispatch, Cairo drawing with theme tokens, text, icons, pointer cursors and resize edges |
| `i18n`, `c` (libc, cairo, xkbcommon, …), `wayland`, `memory` | The modules those depend on |

The regional preferences `settings.timezone()` and `settings.formatsLocale()`
return borrowed strings until the next settings reload. Empty values inherit
the session defaults. `settings.dnd()` reads the persisted Do Not Disturb
setting.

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

`render` draws into a reused buffer that still holds an earlier frame. Paint
every pixel, and replace a translucent background (`CAIRO_OPERATOR_SOURCE`)
instead of blending over it, or it turns opaque and old content shows through.

For apps that do more: `onLoop` runs on every loop iteration before drawing
(take what workers finished, step clock-driven animations); `pointerLeave`,
`handleAxisSource` and `handleAxisStop` serve hover state and touchpad
gestures; `repaintPending`, with `frameDamage`, paces small repaints to the
display instead of the pointer; `returnFocusAppId` and `returnFocusToken` hand
focus to another app on closing. `Options.server_decorations = false` always
draws the kit's own titlebar, for testing it.
Input methods (Fcitx5, IBus) work through text-input-v3 when the App says
where composition goes (`composition`, returning a `window.Composition`
with a target and the caret, or null) and takes what they produce
(`commitComposition` for committed text, `setPreedit` for the text shown
at the caret until then). The host enables, disables and resets the input
for focus and target changes; it advertises no surrounding text.
RediTerm (`src/rediterm/app.zig`) uses all of them.

### Clipboard media and file drops

Apps with a text clipboard can also implement `wantsImage(*App) bool` and
`pasteImage(*App, mime: []const u8, bytes: []const u8)`. Return true only for
an explicit media paste. The host prefers PNG, then accepts JPEG or WebP,
with a 32 MiB limit for images. It can supply text on this route too. Empty
bytes indicate an unavailable or failed transfer. A regular field still
receives only text via `pasteText` with the original 1 MiB limit.

Implement `pasteFailed(*App, primary: bool) void` to handle text transfers
that fail to start, exceed the limit, time out, or encounter a read error.
The argument is true for the primary selection and false for the clipboard.
A failed media request still calls `pasteImage` with the selected MIME type
and empty bytes. Neither path delivers a partial transfer. A new request
on the same channel supersedes the previous one.

For file drops, return a stable destination token from
`fileDropTarget(*App, x: f64, y: f64) ?u64`. Recheck it when the asynchronous
URI list arrives in `receiveFileDrop(*App, token: u64, data: []const u8) bool`.
The host negotiates a copy and never requests source deletion.

## Pointer cursors

The host sends cursor names through the `cursor-shape-v1` protocol when available.
On older compositors it uses `ui.xcursor` to read the session's theme from
`XCURSOR_THEME`, `XCURSOR_PATH` and `XCURSOR_SIZE` (24 by default, clamped
to 1–256). It follows theme inheritance and aliases, chooses the nearest
nominal size and plays the frames with their own delays and hotspots.
Missing shapes fall back to the theme arrow, then a built-in arrow.

Custom hosts using `ui.client_cursor` should call `reset()` on pointer
leave and `step(now_ms)` before flushing Wayland. Include the returned
milliseconds in the next poll timeout when present. The app kit handles
this automatically. A host that will lose filesystem access can call
`preload` after binding the globals and before entering its sandbox.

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
  librsvg, freetype, harfbuzz, fontconfig, xkbcommon and wayland-client)
  and wayland-protocols. The rest of RediWM's build is configured but
  not compiled.
- **Translations:** `i18n.tr` looks up RediWM's catalog, so the app's own
  strings show untranslated.
- **Binary size:** the UI fonts are embedded, so a Debug build is ~40 MB.
