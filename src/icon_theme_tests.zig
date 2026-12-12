//! `listNames` fixtures: every kind of directory that can share an
//! icon-theme search root, on isolated trees that never touch the host's
//! installed themes.

const std = @import("std");
const icon_theme = @import("icon_theme.zig");
const Io = std.Io;

/// Creates `<root>/<name>` with `index` as its `index.theme` and a file at
/// each of `files` (parents created), so a declared subdirectory exists on
/// disk the way a usable theme's does. Every path is composed straight from
/// the arguments: a slice of the scratch buffer passed back into `bufPrint`
/// would alias the destination.
fn writeTheme(io: Io, tmp: std.testing.TmpDir, root: []const u8, name: []const u8, index: []const u8, files: []const []const u8) !void {
    var buf: [512]u8 = undefined;
    const index_path = try std.fmt.bufPrint(&buf, "{s}/{s}/index.theme", .{ root, name });
    try tmp.dir.createDirPath(io, std.fs.path.dirname(index_path).?);
    try tmp.dir.writeFile(io, .{ .sub_path = index_path, .data = index });
    for (files) |file| {
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ root, name, file });
        if (std.fs.path.dirname(path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    }
}

/// The absolute fixture roots, `rootA` searched before `rootB`.
fn searchRoots(a: std.mem.Allocator, io: Io, tmp: std.testing.TmpDir) ![2][]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const first = try std.fmt.allocPrint(a, "{s}/rootA", .{buf[0..n]});
    errdefer a.free(first);
    const second = try std.fmt.allocPrint(a, "{s}/rootB", .{buf[0..n]});
    return .{ first, second };
}

fn expectNames(a: std.mem.Allocator, expected: []const []const u8, actual: []const []const u8) !void {
    defer {
        for (actual[1..]) |name| a.free(name);
        a.free(actual);
    }
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "icon theme names require declared icon subdirectories, not shared index metadata" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // An icon-only theme: declares a subdirectory with its own section.
    try writeTheme(io, tmp, "rootA", "alpha-icons",
        \\[Icon Theme]
        \\Name=Alpha
        \\Directories=48x48/apps
        \\[48x48/apps]
        \\Size=48
        \\Type=Fixed
    , &.{"48x48/apps/web-browser.png"});
    // A cursor-only theme whose generator wrote `[Icon Theme]` metadata:
    // a name and a comment, no icon subdirectories.
    try writeTheme(io, tmp, "rootA", "cursor-art",
        \\[Icon Theme]
        \\Name=Cursor Art
        \\Comment=Cursor-only artwork
    , &.{"cursors/left_ptr"});
    // Icons and cursors together: offered in both selectors.
    try writeTheme(io, tmp, "rootA", "combo-theme",
        \\[Icon Theme]
        \\Name=Combo
        \\Directories=48x48/apps
        \\[48x48/apps]
        \\Size=48
    , &.{ "48x48/apps/web-browser.png", "cursors/left_ptr" });
    // A cursor-only inheritance alias, as Xcursor "default" themes use.
    try writeTheme(io, tmp, "rootA", "default-alias",
        \\[Icon Theme]
        \\Inherits=cursor-art
    , &.{});
    // Icon inheritance does not disqualify a theme that declares its own
    // subdirectories.
    try writeTheme(io, tmp, "rootA", "inherit-icons",
        \\[Icon Theme]
        \\Inherits=alpha-icons
        \\Directories=48x48/apps
        \\[48x48/apps]
        \\Size=48
    , &.{});
    // Scaled directories count as icon subdirectories.
    try writeTheme(io, tmp, "rootA", "scaled-icons",
        \\[Icon Theme]
        \\ScaledDirectories=48x48@2x/apps
        \\[48x48@2x/apps]
        \\Size=48
        \\Scale=2
    , &.{});
    // Hidden: usable through inheritance, never offered as a choice.
    try writeTheme(io, tmp, "rootA", "hidden-icons",
        \\[Icon Theme]
        \\Hidden=true
        \\Directories=48x48/apps
        \\[48x48/apps]
        \\Size=48
    , &.{});
    // Malformed or missing metadata decides nothing.
    try writeTheme(io, tmp, "rootA", "broken-index", "not an index at all", &.{});
    try writeTheme(io, tmp, "rootA", "empty-index", "", &.{});
    try tmp.dir.createDirPath(io, "rootA/no-index");
    try tmp.dir.createDirPath(io, "rootB");

    const base = try searchRoots(a, io, tmp);
    defer {
        for (base) |root| a.free(root);
    }
    const cfg: icon_theme.Config = .{ .theme_name = "", .base_dirs = &base };
    try expectNames(a, &.{ "", "alpha-icons", "combo-theme", "inherit-icons", "scaled-icons" }, try icon_theme.listNames(a, io, cfg));
}

test "one search root's invalid metadata does not hide another root's theme" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const icon_index =
        \\[Icon Theme]
        \\Directories=48x48/apps
        \\[48x48/apps]
        \\Size=48
    ;
    // The first root decides `dup-once` (a valid theme, listed once) and
    // `dup-cursor` (valid cursor-only metadata), but its `dup-broken` is
    // malformed, so the second root's theme of that name is still listed.
    try writeTheme(io, tmp, "rootA", "dup-once", icon_index, &.{});
    try writeTheme(io, tmp, "rootA", "dup-cursor", "[Icon Theme]\nName=Dup Cursor\n", &.{});
    try writeTheme(io, tmp, "rootA", "dup-broken", "garbage", &.{});
    try writeTheme(io, tmp, "rootB", "dup-once", icon_index, &.{});
    try writeTheme(io, tmp, "rootB", "dup-cursor", icon_index, &.{});
    try writeTheme(io, tmp, "rootB", "dup-broken", icon_index, &.{});
    try writeTheme(io, tmp, "rootB", "root-b-only", icon_index, &.{});

    const base = try searchRoots(a, io, tmp);
    defer {
        for (base) |root| a.free(root);
    }
    const cfg: icon_theme.Config = .{ .theme_name = "", .base_dirs = &base };
    // `dup-cursor` stays out: the first root's valid metadata decides the
    // name even though the second root has an icon theme.
    try expectNames(a, &.{ "", "dup-broken", "dup-once", "root-b-only" }, try icon_theme.listNames(a, io, cfg));
}
