# INI files, desktop entries and MIME associations

The public `key_file` module depends only on the Zig standard library. A Redi
app can use it without a window, a compositor connection or GIO. With the
[RediWM package](app-kit.md#setting-up-the-package) in your build, add the
module to the app that needs it.

```zig
const rediwm = b.dependency("rediwm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("key_file", rediwm.module("key_file"));
```

If you only need this library, you can also copy `src/key_file/` into
your project and use `@import("key_file/mod.zig")` from the adjacent Zig
source. This avoids resolving the desktop's package dependencies.

## Read a launcher

Pass the file bytes and the app's chosen message locale. Keep the bytes and
arena alive while using the result. Plain strings borrow the input and
decoded strings use the arena. Copy a list iterator to traverse it again.

```zig
const std = @import("std");
const keys = @import("key_file");

fn describe(arena: std.mem.Allocator, bytes: []const u8, language: []const u8) !void {
    const entry = try keys.DesktopEntry.application(arena, bytes, .parse(language)) orelse return;
    if (!entry.visibleIn("RediWM")) return;
    std.debug.print("{s} — {s}\n", .{ entry.name.?, entry.comment orelse "" });
    var types = entry.mime_types;
    while (try types.next(arena)) |mime| std.debug.print("{s}\n", .{mime});
}
```

`DesktopEntry.parse` reads the main group of any entry, including links,
directories and session files. `application` also requires
`Type=Application` and a nonempty display name. `parseRaw` retains the escape
sequences in every field. All three ignore other groups, including desktop
actions. Use `entries(bytes, "Desktop Action New")` to read a specific action.

Name, GenericName, Comment, Icon and Keywords follow the
[desktop entry locale fallback order](https://specifications.freedesktop.org/desktop-entry/latest/localized-keys.html).
For example, `sr_RS.UTF-8@latin` tries `sr_RS@latin`, `sr_RS`, `sr@latin`,
`sr`, then the untagged key. Pass `.{}` for untagged keys alone.
RediWM's preference for Brazilian Portuguese when the user selects bare
Portuguese lives in the launcher.

## Write or edit a file

`Writer` creates a new file. It supports literal single-line values,
escaped strings and semicolon lists. To embed a literal argument in Exec,
first call `DesktopEntry.quoteArgument`, then give the entire command to
`put` as a string. The two steps handle different quoting rules.

```zig
fn launcher(a: std.mem.Allocator) ![]u8 {
    var out = keys.Writer.init(a);
    defer out.deinit();
    try out.section(keys.DesktopEntry.section);
    try out.put("Type", .{ .raw = "Application" });
    try out.put("Name", .{ .string = "Notes" });
    try out.put("Name[de]", .{ .string = "Notizen" });
    try out.put("Exec", .{ .string = "notes %F" });
    try out.put("MimeType", .{ .list = &.{"text/plain"} });
    return out.toOwnedSlice();
}
```

* `get(bytes, section, key)` returns the last raw value or null.
  `entries` yields all assignments in file order. Use an empty section
  for keys before the first header. Names are case sensitive.
* Blank lines and whole-line comments starting with `#` or `;` are skipped.
  The first equals sign separates the key and value. Outer whitespace
  is trimmed. An incomplete header ends the previous section.
* `set(a, bytes, section, key, .{ .raw = "true" })` replaces duplicate
  assignments with one. Passing null removes all copies in that section.
  Other lines, including comments, retain their original bytes.
* For a raw string use `unescape(arena, raw)`. For a raw list use
  `var list: keys.List = .{ .raw = raw };` and `try list.next(arena)`.
  Splitting comes first so a literal escaped semicolon stays in its item.
* The caller owns the outputs of `set`, `quoteArgument` and `toOwnedSlice`.
  The host handles file size limits, atomic writes and launch policy.

## MIME associations

`MimeApps` represents one [mimeapps.list](https://specifications.freedesktop.org/mime-apps/latest/).
Its groups are `.defaults`, `.added` and `.removed`.

```zig
fn preferNotes(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const file: keys.MimeApps = .{ .content = bytes };
    return file.set(a, .defaults, "text/plain", &.{ "notes.desktop", "editor.desktop" });
}
```

Use `file.ids(.defaults, mime)` for an ordered list and
`file.entries(.defaults)` to scan keys including aliases.
`try keys.MimeApps.preferred(arena, file.ids(.defaults, mime), fallback, available)`
returns the first available ID. Pass a function taking a desktop ID and
returning a boolean. An optional fallback ID counts as available and is
returned if every listed ID is unavailable. An empty ID list
removes the key. An edit affects only the selected group and MIME type.
The calling app supplies file precedence and installed-app checks. Files
reads explicit user choices here, uses `mime_db` for aliases and uses GIO
for system-wide resolution, registration, saving defaults and launching.

Run `zig build test-key-file` or `zig test src/key_file/mod.zig`.
