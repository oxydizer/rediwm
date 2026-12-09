//! Where Xcursor themes are found, and what spawned clients are told.
//!
//! The build installs the phinger-cursors themes into `share/icons` next to
//! `bin/` (zig-out/ or /usr/local), which is not on libXcursor's default
//! path. `init` prepends it to XCURSOR_PATH for this process (wlroots' and
//! Xwayland's loaders) and remembers the value for children.
const std = @import("std");
const i18n = @import("i18n");
const hypr_theme = @import("hyprcursor/theme.zig");
const hypr_meta = @import("hyprcursor/meta.zig");

/// The config value that follows the system cursor theme.
pub const system_theme = "default";

/// libXcursor's search path when XCURSOR_PATH is unset, plus /usr/local.
const default_path = "~/.local/share/icons:~/.icons:/usr/local/share/icons:/usr/share/icons:/usr/share/pixmaps";

var search_path: ?[:0]u8 = null;
/// RediWM's own `share/icons`; its themes list first in the picker.
var bundled_dir: ?[]u8 = null;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn init(allocator: std.mem.Allocator, io: std.Io) void {
    if (search_path != null) return;
    const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch return;
    defer allocator.free(exe_dir);
    const icons = std.fs.path.resolve(allocator, &.{ exe_dir, "..", "share", "icons" }) catch return;
    if (bundled_dir) |old| allocator.free(old);
    bundled_dir = icons;
    const inherited = if (std.c.getenv("XCURSOR_PATH")) |value| std.mem.span(value) else default_path;
    const user_icons = if (std.c.getenv("XDG_DATA_HOME")) |data| std.fmt.allocPrint(allocator, "{s}/icons", .{std.mem.span(data)}) catch return else allocator.dupe(u8, "~/.local/share/icons") catch return;
    defer allocator.free(user_icons);
    const value = std.fmt.allocPrintSentinel(allocator, "{s}:{s}:{s}", .{ icons, user_icons, inherited }, 0) catch return;
    if (setenv("XCURSOR_PATH", value.ptr, 1) != 0) {
        allocator.free(value);
        return;
    }
    search_path = value;
}

pub fn deinit(allocator: std.mem.Allocator) void {
    if (search_path) |path| allocator.free(path);
    search_path = null;
    if (bundled_dir) |dir| allocator.free(dir);
    bundled_dir = null;
}

/// XCURSOR_PATH to hand children, or null to leave theirs alone.
pub fn childSearchPath() ?[]const u8 {
    return search_path;
}

/// The theme name wlroots should load: null means its default search
/// (XCURSOR_THEME, then "default").
pub fn managerTheme(name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.eql(u8, name, system_theme)) return null;
    return name;
}

pub const Format = enum { system, xcursor, hyprcursor };

pub const Theme = struct {
    /// Directory name. `default` is the system Xcursor alias.
    id: []const u8,
    /// Manifest name, or `Name=` from an Xcursor index.theme, else the id.
    label: []const u8,
    /// Built with RediWM (share/icons next to the binary).
    bundled: bool = false,
    format: Format = .xcursor,
};

pub const Choice = struct {
    id: []const u8,
    format: Format,
};

/// Installed Xcursor themes (directories on XCURSOR_PATH with a `cursors/`
/// subdirectory): the system entry, then RediWM's bundled themes, then the
/// rest, each group sorted by label. First path
/// wins for a duplicate name, as for the loaders. Allocated in `arena`.
pub fn list(arena: std.mem.Allocator, io: std.Io) ![]Theme {
    var themes: std.ArrayList(Theme) = .empty;
    try themes.append(arena, .{ .id = system_theme, .label = i18n.tr("System default"), .format = .system });
    const path = if (std.c.getenv("XCURSOR_PATH")) |value| std.mem.span(value) else default_path;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |raw| {
        if (raw.len == 0) continue;
        const base = if (raw[0] == '~') try std.fmt.allocPrint(arena, "{s}{s}", .{ home, raw[1..] }) else raw;
        const bundled = if (bundled_dir) |dir| std.mem.eql(u8, std.mem.trimEnd(u8, base, "/"), dir) else false;
        var dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            // "default" is the system alias that the first entry already covers.
            if (std.mem.eql(u8, entry.name, system_theme) or entry.name[0] == '.') continue;
            if (std.mem.indexOfAny(u8, entry.name, "\"\\") != null) continue;
            if (indexOf(themes.items, .{ .id = entry.name, .format = .xcursor }) != null) continue;
            const cursors = try std.fmt.allocPrint(arena, "{s}/{s}/cursors", .{ base, entry.name });
            var cursors_dir = std.Io.Dir.cwd().openDir(io, cursors, .{}) catch continue;
            cursors_dir.close(io);
            const id = try arena.dupe(u8, entry.name);
            const index_path = try std.fmt.allocPrint(arena, "{s}/{s}/index.theme", .{ base, entry.name });
            const index = std.Io.Dir.cwd().readFileAlloc(io, index_path, arena, .limited(64 << 10)) catch "";
            try themes.append(arena, .{ .id = id, .label = themeName(index) orelse id, .bundled = bundled, .format = .xcursor });
        }
    }
    try appendHyprcursorThemes(arena, io, &themes);
    std.mem.sort(Theme, themes.items[1..], {}, struct {
        fn lessThan(_: void, left: Theme, right: Theme) bool {
            if (left.bundled != right.bundled) return left.bundled;
            return std.ascii.lessThanIgnoreCase(left.label, right.label);
        }
    }.lessThan);
    disambiguate(arena, themes.items);
    return themes.items;
}

/// What the cursor picker should show. A non-empty Hyprcursor id wins, including
/// when its files are missing and the companion is on screen.
pub fn choiceFor(xcursor_id: []const u8, hypr_id: []const u8) Choice {
    if (hypr_id.len > 0) return .{ .id = hypr_id, .format = .hyprcursor };
    if (managerTheme(xcursor_id) == null) return .{ .id = system_theme, .format = .system };
    return .{ .id = xcursor_id, .format = .xcursor };
}

pub fn indexOf(themes: []const Theme, choice: Choice) ?usize {
    for (themes, 0..) |theme, i| {
        if (theme.format == choice.format and std.mem.eql(u8, theme.id, choice.id)) return i;
    }
    return null;
}

/// First matching Hyprcursor directory, in the same order as the picker.
/// The caller frees the path.
pub fn hyprcursorPath(allocator: std.mem.Allocator, io: std.Io, id: []const u8) !?[]u8 {
    if (!validHyprId(id)) return null;
    var roots: std.ArrayList([]u8) = .empty;
    defer {
        for (roots.items) |root| allocator.free(root);
        roots.deinit(allocator);
    }
    try collectHyprRoots(allocator, &roots);
    for (roots.items) |root| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, id });
        if (std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false })) |dir| {
            defer dir.close(io);
            if (hypr_theme.hasManifest(io, dir)) return path;
        } else |_| {}
        allocator.free(path);
    }
    return null;
}

fn appendHyprcursorThemes(arena: std.mem.Allocator, io: std.Io, themes: *std.ArrayList(Theme)) !void {
    var roots: std.ArrayList([]u8) = .empty;
    defer roots.deinit(arena);
    try collectHyprRoots(arena, &roots);
    for (roots.items) |root| {
        const bundled = if (bundled_dir) |dir| std.mem.eql(u8, std.mem.trimEnd(u8, root, "/"), dir) else false;
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (entry.kind != .directory or !validHyprId(entry.name)) continue;
            if (indexOf(themes.items, .{ .id = entry.name, .format = .hyprcursor }) != null) continue;
            const theme_dir = dir.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            defer theme_dir.close(io);
            if (!hypr_theme.hasManifest(io, theme_dir)) continue;
            const id = try arena.dupe(u8, entry.name);
            const label = hyprLabel(arena, io, theme_dir) orelse id;
            try themes.append(arena, .{ .id = id, .label = label, .bundled = bundled, .format = .hyprcursor });
        }
    }
}

fn collectHyprRoots(allocator: std.mem.Allocator, roots: *std.ArrayList([]u8)) !void {
    if (bundled_dir) |dir| try appendRoot(allocator, roots, dir);
    const home = if (std.c.getenv("HOME")) |value| std.mem.span(value) else "";
    if (std.c.getenv("XDG_DATA_HOME")) |value| {
        const path = try std.fmt.allocPrint(allocator, "{s}/icons", .{std.mem.span(value)});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    } else if (home.len > 0) {
        const path = try std.fmt.allocPrint(allocator, "{s}/.local/share/icons", .{home});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
    if (home.len > 0) {
        const path = try std.fmt.allocPrint(allocator, "{s}/.icons", .{home});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
    const data_dirs = if (std.c.getenv("XDG_DATA_DIRS")) |value| std.mem.span(value) else "/usr/local/share:/usr/share";
    var dirs = std.mem.splitScalar(u8, data_dirs, ':');
    while (dirs.next()) |entry| {
        if (entry.len == 0) continue;
        const path = try std.fmt.allocPrint(allocator, "{s}/icons", .{entry});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
}

fn appendRoot(allocator: std.mem.Allocator, roots: *std.ArrayList([]u8), path: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return;
    for (roots.items) |have| if (std.mem.eql(u8, have, trimmed)) return;
    try roots.append(allocator, try allocator.dupe(u8, trimmed));
}

fn validHyprId(id: []const u8) bool {
    return id.len != 0 and id[0] != '.' and std.mem.indexOfAny(u8, id, "/\r\n\"") == null and hypr_meta.safeRelative(id);
}

fn hyprLabel(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ?[]u8 {
    const manifest = hypr_theme.readManifest(arena, io, dir) catch return null;
    defer hypr_meta.deinitManifest(arena, manifest);
    if (manifest.name.len == 0) return null;
    return arena.dupe(u8, manifest.name) catch null;
}

fn disambiguate(arena: std.mem.Allocator, themes: []Theme) void {
    for (themes, 0..) |theme, index| {
        if (!labelCollides(themes, index)) continue;
        themes[index].label = switch (theme.format) {
            .system => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("System") }) catch continue,
            .xcursor => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("Xcursor") }) catch continue,
            .hyprcursor => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("Hyprcursor") }) catch continue,
        };
    }
    for (themes, 0..) |theme, index| {
        if (!labelCollides(themes, index)) continue;
        themes[index].label = std.fmt.allocPrint(arena, "{s}, {s}", .{ theme.label, theme.id }) catch continue;
    }
}

fn labelCollides(themes: []const Theme, index: usize) bool {
    for (themes, 0..) |other, other_index| {
        if (other_index != index and std.ascii.eqlIgnoreCase(other.label, themes[index].label)) return true;
    }
    return false;
}

/// `Name=` in the `[Icon Theme]` group.
fn themeName(index: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, index, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Icon Theme]");
            continue;
        }
        if (!in_group or !std.mem.startsWith(u8, line, "Name")) continue;
        const rest = std.mem.trimStart(u8, line["Name".len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        const name = std.mem.trim(u8, rest[1..], " \t");
        if (name.len > 0) return name;
    }
    return null;
}

fn containsDir(path: []const u8, dir: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, ':');
    while (parts.next()) |entry| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, entry, "/"), dir)) return true;
    }
    return false;
}

test "system theme keeps wlroots' default lookup" {
    try std.testing.expectEqual(@as(?[]const u8, null), managerTheme("default"));
    try std.testing.expectEqual(@as(?[]const u8, null), managerTheme(""));
    try std.testing.expectEqualStrings("phinger-cursors-dark", managerTheme("phinger-cursors-dark").?);
}

test "search path entries match with or without a trailing slash" {
    try std.testing.expect(containsDir("/a/share/icons/:/usr/share/icons", "/a/share/icons"));
    try std.testing.expect(!containsDir("/a/share/icons2", "/a/share/icons"));
}

test "theme names come from the Icon Theme group only" {
    try std.testing.expectEqualStrings("Phinger Cursors (dark)", themeName("[Icon Theme]\nName=Phinger Cursors (dark)\nComment=x\n").?);
    try std.testing.expectEqualStrings("Real", themeName("[Other]\nName=Wrong\n[Icon Theme]\nName[de]=Nein\nName = Real\n").?);
    try std.testing.expectEqual(@as(?[]const u8, null), themeName("[Icon Theme]\nInherits=Adwaita\n"));
}
