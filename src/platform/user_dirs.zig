//! XDG user directories: the `user-dirs.dirs` entries that name the user's
//! Pictures, Videos and friends. The file is parsed, never sourced or
//! executed, and no external command runs: a value is a double-quoted
//! absolute path, or `$HOME` with an optional path after it. Anything else
//! is invalid and the caller applies its own fallback.
const std = @import("std");

/// The largest `user-dirs.dirs` read, matching the bound `icon_theme.zig`
/// already uses for the same file.
const max_file = 64 * 1024;
const max_path = 4096;

pub const Error = error{
    /// `HOME` is unset or empty; the caller must report this, not guess.
    NoHomeDirectory,
    OutOfMemory,
};

/// The configured directory for `key` (`"XDG_PICTURES_DIR"`,
/// `"XDG_VIDEOS_DIR"`, ...), allocated with `a`, or null when the entry is
/// missing or invalid — the caller picks the fallback it documents.
/// A missing or unreadable configuration file is not an error.
pub fn resolve(a: std.mem.Allocator, io: std.Io, env: std.process.Environ, key: []const u8) Error!?[]u8 {
    const home = env.getPosix("HOME") orelse return error.NoHomeDirectory;
    if (home.len == 0) return error.NoHomeDirectory;

    var file_buf: [max_path]u8 = undefined;
    const file = configPath(&file_buf, home, env.getPosix("XDG_CONFIG_HOME")) orelse return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(max_file)) catch return null;
    defer a.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..equals], " \t"), key)) continue;
        return configured(a, home, std.mem.trim(u8, line[equals + 1 ..], " \t"));
    }
    return null;
}

/// `$XDG_CONFIG_HOME/user-dirs.dirs`, or `$HOME/.config/user-dirs.dirs` when
/// `XDG_CONFIG_HOME` is unset or empty. null when the path does not fit.
fn configPath(buf: []u8, home: []const u8, config_home: ?[:0]const u8) ?[]const u8 {
    if (config_home) |base| if (base.len > 0)
        return std.fmt.bufPrint(buf, "{s}/user-dirs.dirs", .{base}) catch return null;
    return std.fmt.bufPrint(buf, "{s}/.config/user-dirs.dirs", .{home}) catch return null;
}

/// One entry's value: `"$HOME"`, `"$HOME/…"` or an absolute path, quoted.
/// Relative, unquoted or empty values are invalid (null).
fn configured(a: std.mem.Allocator, home: []const u8, raw: []const u8) Error!?[]u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    const value = raw[1 .. raw.len - 1];
    if (value.len == 0) return null;
    if (std.mem.eql(u8, value, "$HOME")) return try a.dupe(u8, home);
    if (std.mem.startsWith(u8, value, "$HOME/")) {
        if (value.len == "$HOME/".len) return null;
        return try std.fs.path.join(a, &.{ home, value["$HOME/".len..] });
    }
    if (value[0] != '/') return null;
    return try a.dupe(u8, value);
}

const t = std.testing;

/// `entries` are `"KEY=VALUE"` strings; the environ borrows them and the
/// caller's stack block, which outlives the resolve call.
fn expectDir(entries: []const [*:0]const u8, key: []const u8, expected: ?[]const u8) !void {
    var storage: [5]?[*:0]const u8 = @splat(null);
    for (entries, storage[0..entries.len]) |entry, *slot| slot.* = entry;
    const env: std.process.Environ = .{ .block = .{ .slice = storage[0..entries.len :null] } };
    const found = try resolve(t.allocator, t.io, env, key);
    defer if (found) |path| t.allocator.free(path);
    if (expected) |wanted| {
        try t.expectEqualStrings(wanted, found.?);
    } else try t.expect(found == null);
}

test "a customized and localized directory resolves, with spaces" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, "cfg");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "cfg/user-dirs.dirs",
        .data = "# managed by xdg-user-dirs\n" ++
            "XDG_PICTURES_DIR=\"$HOME/Snap pics\"\n" ++
            "XDG_VIDEOS_DIR=\"/data/My Videos\"\n" ++
            "XDG_MUSIC_DIR=\"$HOME\"\n",
    });
    const cfg = try std.fmt.allocPrintSentinel(t.allocator, "XDG_CONFIG_HOME={s}/cfg", .{root}, 0);
    defer t.allocator.free(cfg);
    const home = try std.fmt.allocPrintSentinel(t.allocator, "HOME={s}", .{root}, 0);
    defer t.allocator.free(home);
    const pictures = try std.fmt.allocPrint(t.allocator, "{s}/Snap pics", .{root});
    defer t.allocator.free(pictures);

    var storage: [3]?[*:0]const u8 = @splat(null);
    storage[0] = home.ptr;
    storage[1] = cfg.ptr;
    const env: std.process.Environ = .{ .block = .{ .slice = storage[0..2 :null] } };

    for ([_][]const u8{ "XDG_PICTURES_DIR", "XDG_VIDEOS_DIR", "XDG_MUSIC_DIR" }) |key| {
        const found = try resolve(t.allocator, t.io, env, key);
        defer if (found) |path| t.allocator.free(path);
        const wanted: []const u8 = switch (key[4]) {
            'P' => pictures,
            'V' => "/data/My Videos",
            else => root,
        };
        try t.expectEqualStrings(wanted, found.?);
    }
}

test "the default configuration location is $HOME/.config" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, ".config");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/user-dirs.dirs", .data = "XDG_VIDEOS_DIR=\"$HOME/Films\"\n" });
    const home = try std.fmt.allocPrintSentinel(t.allocator, "HOME={s}", .{root}, 0);
    defer t.allocator.free(home);
    const films = try std.fmt.allocPrint(t.allocator, "{s}/Films", .{root});
    defer t.allocator.free(films);

    var storage: [2]?[*:0]const u8 = @splat(null);
    storage[0] = home.ptr;
    const env: std.process.Environ = .{ .block = .{ .slice = storage[0..1 :null] } };
    const found = (try resolve(t.allocator, t.io, env, "XDG_VIDEOS_DIR")).?;
    defer t.allocator.free(found);
    try t.expectEqualStrings(films, found);
}

test "a missing configuration file, entry or value falls back" {
    // A home with no user-dirs.dirs anywhere: never the developer's own.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const home = try std.fmt.allocPrintSentinel(t.allocator, "HOME={s}", .{root}, 0);
    defer t.allocator.free(home);
    const missing = try std.fmt.allocPrintSentinel(t.allocator, "XDG_CONFIG_HOME={s}/no-such-config", .{root}, 0);
    defer t.allocator.free(missing);

    try expectDir(&.{home.ptr}, "XDG_PICTURES_DIR", null);
    try expectDir(&.{ home.ptr, missing.ptr }, "XDG_VIDEOS_DIR", null);
    try expectDir(&.{ home.ptr, @as([*:0]const u8, "XDG_CONFIG_HOME=") }, "XDG_PICTURES_DIR", null);
}

test "invalid entries resolve to null, without a valid one" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "user-dirs.dirs",
        .data = "XDG_PICTURES_DIR=\"relative\"\n" ++
            "XDG_VIDEOS_DIR=\"\"\n" ++
            "XDG_TEMPLATES_DIR=$HOME/Unquoted\n" ++
            "XDG_MUSIC_DIR=\"Music\"\n" ++
            "XDG_DESKTOP_DIR=\"$HOME/Desktop\n",
    });
    const cfg = try std.fmt.allocPrintSentinel(t.allocator, "XDG_CONFIG_HOME={s}", .{root}, 0);
    defer t.allocator.free(cfg);
    var storage: [3]?[*:0]const u8 = @splat(null);
    storage[0] = "HOME=/home/anon".ptr;
    storage[1] = cfg.ptr;
    const env: std.process.Environ = .{ .block = .{ .slice = storage[0..2 :null] } };

    for ([_][]const u8{ "XDG_PICTURES_DIR", "XDG_VIDEOS_DIR", "XDG_TEMPLATES_DIR", "XDG_MUSIC_DIR", "XDG_DESKTOP_DIR", "XDG_PUBLICSHARE_DIR" }) |key| {
        const found = try resolve(t.allocator, t.io, env, key);
        defer if (found) |path| t.allocator.free(path);
        try t.expect(found == null);
    }
}

test "missing or empty HOME is an explicit error" {
    try t.expectError(error.NoHomeDirectory, resolve(t.allocator, t.io, .empty, "XDG_PICTURES_DIR"));
    var storage: [2]?[*:0]const u8 = @splat(null);
    storage[0] = "HOME=".ptr;
    const env: std.process.Environ = .{ .block = .{ .slice = storage[0..1 :null] } };
    try t.expectError(error.NoHomeDirectory, resolve(t.allocator, t.io, env, "XDG_VIDEOS_DIR"));
}
