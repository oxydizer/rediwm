//! Loads and saves of a `config.toml` that is no file, or not as expected.
const std = @import("std");
const loader = @import("loader.zig");
const setting_save = @import("setting_save.zig");
const Io = std.Io;
const t = std.testing;

extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;

fn leftovers(io: Io, dir: Io.Dir) !usize {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) count += 1;
    }
    return count;
}

test "a config that is no file is refused by every load and save, and left alone" {
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const pipe = try std.fmt.allocPrintSentinel(a, "{s}/pipe", .{root}, 0);
    try t.expectEqual(@as(c_int, 0), mkfifo(pipe, 0o640));
    try tmp.dir.symLink(io, "pipe", "link", .{});
    try tmp.dir.createDir(io, "folder", .default_dir);
    for ([_][]const u8{ "pipe", "link", "folder" }) |name| {
        const path = try std.fs.path.join(a, &.{ root, name });
        const entry = try std.fmt.allocPrintSentinel(a, "REDIWM_CONFIG={s}", .{path}, 0);
        const entries = [_:null]?[*:0]const u8{entry.ptr};
        const env: std.process.Environ = .{ .block = .{ .slice = &entries } };
        const before = try tmp.dir.statFile(io, name, .{ .follow_symlinks = false });

        try t.expect(loader.fileExists(io, path));
        try t.expectError(error.NotRegular, loader.load(path, t.allocator, io, env));
        try t.expectError(error.NotRegular, loader.loadDefault(t.allocator, io, env));
        try t.expectError(error.NotRegular, loader.generateDefault(io, path));
        try t.expectError(error.NotRegular, setting_save.saveAccent(t.allocator, io, path, .{ 1, 0, 0, 1 }));
        try t.expectError(error.NotRegular, setting_save.saveInputOrCreate(t.allocator, io, path, "key_repeat_rate", 30));
        try t.expectError(error.NotRegular, setting_save.saveScreenshotDestination(t.allocator, io, path, true));
        try t.expectError(error.NotRegular, setting_save.selectTheme(t.allocator, io, path, "rediwm-light", false));
        // Nor when it takes the file's place while a save is on its way.
        try t.expectError(error.NotRegular, setting_save.writeChecked(t.allocator, io, path, "[input]\nkey_repeat_rate = 30\n", ""));
        try t.expectError(error.NotRegular, setting_save.saveInputDevice(t.allocator, io, path, "a", "natural_scroll", true));
        try t.expectError(error.NotRegular, @import("output_save.zig").prepare(t.allocator, io, path, "DP-1", .{ .scale = 2 }, env));
        loader.replaceThemeSection(t.allocator, io, path, .{ .font_size = 20 });
        loader.replaceTaskbarThemeSection(t.allocator, io, path, .{});

        const after = try tmp.dir.statFile(io, name, .{ .follow_symlinks = false });
        try t.expectEqual(before.inode, after.inode);
        try t.expectEqual(before.kind, after.kind);
    }
    try t.expectEqual(@as(usize, 0), try leftovers(io, tmp.dir));
}

test "ordinary saves keep the mode, the rest of the text and a link's target" {
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/config.toml", .{root}, 0);
    const text = "# mine\n[input]\nkey_repeat_rate = 20 # slow\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = text });
    try t.expectEqual(@as(c_int, 0), std.c.chmod(path, 0o600));
    try setting_save.saveInput(t.allocator, io, path, "key_repeat_rate", 30);
    try t.expectEqualStrings("# mine\n[input]\nkey_repeat_rate = 30 # slow\n", try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096)));
    loader.replaceThemeSection(t.allocator, io, path, .{ .font_size = 20 });
    const saved = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
    try t.expect(std.mem.startsWith(u8, saved, "# mine\n[input]\nkey_repeat_rate = 30 # slow\n") and std.mem.indexOf(u8, saved, "font_size = 20") != null);
    try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt((try tmp.dir.statFile(io, "config.toml", .{})).permissions))) & 0o777);

    // What is written in place goes through a link, which stays one.
    try tmp.dir.symLink(io, "config.toml", "link", .{});
    const link = try std.fs.path.join(a, &.{ root, "link" });
    loader.replaceThemeSection(t.allocator, io, link, .{ .font_size = 22 });
    try t.expectEqual(Io.File.Kind.sym_link, (try tmp.dir.statFile(io, "link", .{ .follow_symlinks = false })).kind);
    try t.expect(std.mem.indexOf(u8, try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096)), "font_size = 22") != null);

    // Missing: a section is still a file's beginning. Too large to read: it
    // keeps what it has.
    const fresh = try std.fs.path.join(a, &.{ root, "fresh.toml" });
    loader.replaceThemeSection(t.allocator, io, fresh, .{ .font_size = 20 });
    try t.expect(std.mem.startsWith(u8, try tmp.dir.readFileAlloc(io, "fresh.toml", a, .limited(4096)), "[theme]"));
    const large = try a.alloc(u8, (1 << 20) + 5);
    @memset(large, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "large.toml", .data = large });
    loader.replaceThemeSection(t.allocator, io, try std.fs.path.join(a, &.{ root, "large.toml" }), .{ .font_size = 20 });
    try t.expectEqual(@as(u64, large.len), (try tmp.dir.statFile(io, "large.toml", .{})).size);
    try t.expectEqual(@as(usize, 0), try leftovers(io, tmp.dir));
}

test "a save through links changes the file they lead to, and nothing else" {
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // The usual shape: ~/.config/rediwm/config.toml into a folder of dotfiles,
    // here once more removed.
    try tmp.dir.createDirPath(io, "home/rediwm");
    try tmp.dir.createDirPath(io, "dotfiles/desk");
    const text = "# mine\n[input]\nkey_repeat_rate = 20 # slow\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/desk/config.toml", .data = text });
    const target = try std.fmt.allocPrintSentinel(a, "{s}/dotfiles/desk/config.toml", .{root}, 0);
    try t.expectEqual(@as(c_int, 0), std.c.chmod(target, 0o664));
    try tmp.dir.symLink(io, "desk/config.toml", "dotfiles/current", .{});
    try tmp.dir.symLink(io, "../../dotfiles/current", "home/rediwm/relative.toml", .{});
    try tmp.dir.symLink(io, target, "home/rediwm/absolute.toml", .{});
    const env: std.process.Environ = .empty;
    for ([_][]const u8{ "relative.toml", "absolute.toml" }, 0..) |name, i| {
        const path = try std.fs.path.join(a, &.{ root, "home/rediwm", name });
        try setting_save.saveInput(t.allocator, io, path, "key_repeat_rate", @intCast(30 + i));
        try setting_save.saveInputDevice(t.allocator, io, path, "mouse", "natural_scroll", true);
        try setting_save.saveInputOrCreate(t.allocator, io, path, "key_repeat_delay", @intCast(300 + i));
        try setting_save.saveScreenshotDestination(t.allocator, io, path, true);
        loader.replaceThemeSection(t.allocator, io, path, .{ .font_size = @floatFromInt(20 + i) });
        {
            var staged = try @import("output_save.zig").prepare(t.allocator, io, path, "DP-1", .{ .scale = 2 }, env);
            defer staged.deinit();
            try staged.publish();
        }
        var cfg = try loader.load(path, t.allocator, io, env);
        defer cfg.deinit();
        try @import("shortcut_save.zig").saveCustomCommand(t.allocator, io, &cfg, "note", "true");

        const saved = try tmp.dir.readFileAlloc(io, "dotfiles/desk/config.toml", a, .limited(1 << 16));
        for ([_][]const u8{
            "# mine\n",                       try std.fmt.allocPrint(a, "key_repeat_rate = {d} # slow", .{30 + i}),
            "id = \"mouse\"",                 try std.fmt.allocPrint(a, "key_repeat_delay = {d}", .{300 + i}),
            "screenshot_save_to_disk = true", try std.fmt.allocPrint(a, "font_size = {d}", .{20 + i}),
            "name = \"DP-1\"",                "note",
        }) |wanted| try t.expect(std.mem.indexOf(u8, saved, wanted) != null);
        const now = try tmp.dir.statFile(io, "dotfiles/desk/config.toml", .{ .follow_symlinks = false });
        try t.expect(now.kind == .file);
        try t.expectEqual(@as(u32, 0o664), @as(u32, @intCast(@backingInt(now.permissions))) & 0o777);
        for ([_][]const u8{ "home/rediwm/relative.toml", "home/rediwm/absolute.toml", "dotfiles/current" }) |link|
            try t.expectEqual(Io.File.Kind.sym_link, (try tmp.dir.statFile(io, link, .{ .follow_symlinks = false })).kind);
    }
    // Nothing is left in either folder.
    for ([_]struct { []const u8, usize }{ .{ "home/rediwm", 2 }, .{ "dotfiles", 2 }, .{ "dotfiles/desk", 1 } }) |folder| {
        var dir = try tmp.dir.openDir(io, folder[0], .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var count: usize = 0;
        while (try it.next(io)) |_| count += 1;
        try t.expectEqual(folder[1], count);
    }
}

test "a config whose link leads nowhere is not made, and one that cannot be read keeps its text" {
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/config.toml", .{root}, 0);
    const entry = try std.fmt.allocPrintSentinel(a, "REDIWM_CONFIG={s}", .{path}, 0);
    const entries = [_:null]?[*:0]const u8{entry.ptr};
    const env: std.process.Environ = .{ .block = .{ .slice = &entries } };
    try tmp.dir.symLink(io, "target.toml", "config.toml", .{});
    try t.expectError(error.DanglingLink, loader.generateDefault(io, path));
    try t.expectError(error.DanglingLink, setting_save.saveInputOrCreate(t.allocator, io, path, "key_repeat_rate", 30));
    try t.expectError(error.DanglingLink, setting_save.saveScreenshotDestination(t.allocator, io, path, true));
    loader.replaceThemeSection(t.allocator, io, path, .{ .font_size = 20 });
    // The desktop starts with the built-in settings.
    var cfg = try loader.loadDefault(t.allocator, io, env);
    defer cfg.deinit();
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "target.toml", .{}));

    const text = "[input]\nkey_repeat_rate = 20\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "target.toml", .data = text });
    // Someone else's save is on its way: that one wins.
    try tmp.dir.writeFile(io, .{ .sub_path = "target.toml.setting-save.tmp", .data = "theirs" });
    try t.expectError(error.PathAlreadyExists, setting_save.saveInput(t.allocator, io, path, "key_repeat_rate", 30));
    try tmp.dir.deleteFile(io, "target.toml.setting-save.tmp");
    try t.expectError(error.ConfigChanged, setting_save.writeChecked(t.allocator, io, path, "[input]\nkey_repeat_rate = 30\n", "[input]\n"));
    if (std.c.geteuid() != 0) {
        const target = try std.fmt.allocPrintSentinel(a, "{s}/target.toml", .{root}, 0);
        try t.expectEqual(@as(c_int, 0), std.c.chmod(target, 0));
        try t.expectError(error.AccessDenied, setting_save.saveInput(t.allocator, io, path, "key_repeat_rate", 30));
        loader.replaceThemeSection(t.allocator, io, path, .{ .font_size = 20 });
        try t.expectEqual(@as(c_int, 0), std.c.chmod(target, 0o600));
    }
    try t.expectEqualStrings(text, try tmp.dir.readFileAlloc(io, "target.toml", a, .limited(4096)));
    try t.expectEqual(Io.File.Kind.sym_link, (try tmp.dir.statFile(io, "config.toml", .{ .follow_symlinks = false })).kind);
    try t.expectEqual(@as(usize, 0), try leftovers(io, tmp.dir));
}
