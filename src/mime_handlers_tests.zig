const std = @import("std");
const handlers = @import("mime_handlers.zig");

test "native preferences skip masked defaults and preserve unrelated associations" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var values: [4:null]?[*:0]const u8 = undefined;
    inline for (.{ "XDG_CONFIG_HOME={s}", "XDG_CONFIG_DIRS={s}/missing", "XDG_DATA_HOME={s}/user", "XDG_DATA_DIRS={s}/system" }, 0..) |pattern, i| {
        values[i] = (try std.fmt.allocPrintSentinel(a, pattern, .{root}, 0)).ptr;
    }
    const env: std.process.Environ = .{ .block = .{ .slice = &values } };
    try tmp.dir.createDirPath(io, "user/applications");
    try tmp.dir.createDirPath(io, "system/applications");
    const launcher = "[Desktop Entry]\nType=Application\nName=Example\nExec=/bin/true %F\nMimeType=text/plain;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/masked.desktop", .data = launcher ++ "Hidden=true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "system/applications/masked.desktop", .data = launcher });
    try tmp.dir.writeFile(io, .{ .sub_path = "exported.desktop", .data = launcher });
    try tmp.dir.symLink(io, "../../exported.desktop", "system/applications/editor.desktop", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "system/applications/other.desktop", .data = launcher });
    try tmp.dir.writeFile(io, .{ .sub_path = "mimeapps.list", .data = "[Default Applications]\ntext/plain=masked.desktop;editor.desktop;\nimage/png=viewer.desktop;\n[Removed Associations]\ntext/plain=other.desktop;\n" });
    const catalog = try handlers.Catalog.load(a, io, env);
    const choices = try catalog.handlers(a, io, env, "text/plain");
    try testing.expect(choices.explicit);
    try testing.expectEqualStrings("editor.desktop", choices.first().?.id);
    try testing.expectEqual(1, choices.list.count());
    try handlers.saveIn(io, env, "other.desktop", &.{"text/plain"});
    const updated = try catalog.handlers(a, io, env, "text/plain");
    try testing.expectEqualStrings("other.desktop", updated.first().?.id);
    const saved = try tmp.dir.readFileAlloc(io, "mimeapps.list", a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, saved, "image/png=viewer.desktop;") != null);
}

test "registering an AppImage preserves existing defaults and adds one unhandled scheme" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var values: [4:null]?[*:0]const u8 = undefined;
    inline for (.{ "XDG_CONFIG_HOME={s}", "XDG_CONFIG_DIRS={s}/missing", "XDG_DATA_HOME={s}/user", "XDG_DATA_DIRS={s}/system" }, 0..) |pattern, i| {
        values[i] = (try std.fmt.allocPrintSentinel(a, pattern, .{root}, 0)).ptr;
    }
    const env: std.process.Environ = .{ .block = .{ .slice = &values } };
    try tmp.dir.createDirPath(io, "user/applications");
    try tmp.dir.createDirPath(io, "system/applications");
    const prefix = "[Desktop Entry]\nType=Application\nName=Example\nExec=/bin/true %U\nMimeType=";
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/portable.desktop", .data = prefix ++ "text/plain;application/x-unhandled-type;application/x-implicit-type;x-scheme-handler/new-scheme;x-scheme-handler/existing-scheme;x-scheme-handler/implicit-scheme;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "system/applications/existing.desktop", .data = prefix ++ "text/plain;application/x-implicit-type;x-scheme-handler/existing-scheme;x-scheme-handler/implicit-scheme;\n" });
    const original = "[Default Applications]\ntext/plain=existing.desktop;\nx-scheme-handler/existing-scheme=existing.desktop;\nimage/png=another.desktop;\n[Removed Associations]\ntext/plain=portable.desktop;other.desktop;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "mimeapps.list", .data = original });
    const kinds = &.{ "text/plain", "application/x-unhandled-type", "application/x-implicit-type", "x-scheme-handler/new-scheme", "x-scheme-handler/existing-scheme", "x-scheme-handler/implicit-scheme" };
    try handlers.registerIn(io, env, "portable.desktop", kinds);
    const saved = try tmp.dir.readFileAlloc(io, "mimeapps.list", a, .limited(4096));
    const file: @import("key_file").MimeApps = .{ .content = saved };
    try testing.expectEqualStrings("existing.desktop;", file.ids(.defaults, "text/plain").raw);
    try testing.expectEqualStrings("existing.desktop;", file.ids(.defaults, "x-scheme-handler/existing-scheme").raw);
    try testing.expectEqualStrings("portable.desktop;", file.ids(.defaults, "x-scheme-handler/new-scheme").raw);
    try testing.expectEqualStrings("another.desktop;", file.ids(.defaults, "image/png").raw);
    try testing.expectEqualStrings("", file.ids(.defaults, "application/x-unhandled-type").raw);
    try testing.expectEqualStrings("", file.ids(.defaults, "application/x-implicit-type").raw);
    try testing.expectEqualStrings("existing.desktop;portable.desktop;", file.ids(.added, "application/x-implicit-type").raw);
    try testing.expectEqualStrings("", file.ids(.defaults, "x-scheme-handler/implicit-scheme").raw);
    try testing.expectEqualStrings("other.desktop;", file.ids(.removed, "text/plain").raw);
    try testing.expectEqualStrings("portable.desktop;", file.ids(.added, "text/plain").raw);
    const catalog = try handlers.Catalog.load(a, io, env);
    const choices = try catalog.handlers(a, io, env, "text/plain");
    try testing.expectEqualStrings("existing.desktop", choices.first().?.id);
    try testing.expect(choices.list.contains("portable.desktop"));
    const implicit = try catalog.handlers(a, io, env, "x-scheme-handler/implicit-scheme");
    try testing.expectEqualStrings("existing.desktop", implicit.first().?.id);
    try handlers.registerIn(io, env, "portable.desktop", kinds);
    const again = try tmp.dir.readFileAlloc(io, "mimeapps.list", a, .limited(4096));
    try testing.expectEqualStrings(saved, again);
}

test "Open With persists MIME defaults without rewriting independent URI defaults" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var values: [4:null]?[*:0]const u8 = undefined;
    inline for (.{ "XDG_CONFIG_HOME={s}", "XDG_CONFIG_DIRS={s}/missing", "XDG_DATA_HOME={s}/user", "XDG_DATA_DIRS={s}/system" }, 0..) |pattern, i| {
        values[i] = (try std.fmt.allocPrintSentinel(a, pattern, .{root}, 0)).ptr;
    }
    const env: std.process.Environ = .{ .block = .{ .slice = &values } };
    try tmp.dir.createDirPath(io, "user/applications");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/new.desktop", .data = "[Desktop Entry]\nType=Application\nName=New\nExec=/bin/true %U\nMimeType=inode/directory;\n" });
    const original = "[Default Applications]\ninode/directory=old.desktop;\nx-scheme-handler/file=uri.desktop;\nimage/png=viewer.desktop;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "mimeapps.list", .data = original });
    try testing.expectError(error.ApplicationUnavailable, handlers.saveOpenWith(io, env, "missing.desktop", "inode/directory"));
    const unchanged = try handlers.readUser(a, io, env);
    try testing.expectEqualStrings(original, unchanged.content);
    try handlers.saveOpenWith(io, env, "new.desktop", "inode/directory");
    const file = try handlers.readUser(a, io, env);
    try testing.expectEqualStrings("new.desktop;", file.ids(.defaults, "inode/directory").raw);
    try testing.expectEqualStrings("uri.desktop;", file.ids(.defaults, "x-scheme-handler/file").raw);
    try testing.expectEqualStrings("viewer.desktop;", file.ids(.defaults, "image/png").raw);
    // Control Center's file-manager selection intentionally keeps its
    // existing legacy file URI cleanup behavior.
    try handlers.saveIn(io, env, "new.desktop", &.{"inode/directory"});
    const settings = try handlers.readUser(a, io, env);
    try testing.expectEqualStrings("", settings.ids(.defaults, "x-scheme-handler/file").raw);
}
