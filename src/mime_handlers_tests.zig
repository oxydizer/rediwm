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
