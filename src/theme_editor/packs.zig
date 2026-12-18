//! Opening, writing, saving and deleting the editor's theme packs. A pack is
//! written as `[meta]` (format 1), the `[theme]` tokens through the theme
//! file writer (canonical: comments are not kept), then the sections the
//! editor does not edit (`[taskbar_theme]`, `[layout]`, `[assets]`) as the
//! pack it came from had them. Saving only ever writes the user's pack
//! directory (`theme_pack.userDir`), never a system one.
const std = @import("std");
const ui = @import("ui");
const theme_pack = @import("config").theme_pack;
const theme = ui.theme;
const Theme = theme.Theme;
const A = std.mem.Allocator;
const Io = std.Io;

pub const Meta = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8 = "",
    author: []const u8 = "",
    license: []const u8 = "",
    description: []const u8 = "",
};

/// What a draft keeps of the pack it was opened from.
pub const Source = struct {
    meta: Meta,
    /// The pack's directory, or empty for an embedded pack.
    root: []const u8 = "",
    /// Sections the editor leaves alone, verbatim.
    carried: []const u8 = "",
    user_installed: bool = false,
    tokens: Theme,

    pub fn of(a: A, pack: theme_pack.Pack) !Source {
        return .{
            .meta = .{ .id = pack.id, .name = pack.name, .version = pack.version, .author = pack.author, .license = pack.license, .description = pack.description },
            .root = pack.root,
            .carried = try carried(a, pack.bytes),
            .user_installed = pack.user_installed,
            .tokens = pack.tokens,
        };
    }
};

/// The sections of `bytes` other than `[meta]` and `[theme]`, with their
/// headers, each ending in a newline.
pub fn carried(a: A, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var keep = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            const name = std.mem.trim(u8, line[1 .. std.mem.indexOfScalar(u8, line, ']') orelse line.len], " \t");
            keep = !std.mem.eql(u8, name, "meta") and !std.mem.eql(u8, name, "theme");
            if (keep and out.items.len > 0) try out.append(a, '\n');
        }
        if (!keep or line.len == 0) continue;
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// Text a theme file's quoted strings can hold (no escapes exist).
pub fn plainText(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\"\n\r\\") == null;
}

/// A pack ID from a display name: lower case, runs of other characters as
/// one '-', at most 64 bytes. Empty when nothing usable is left.
pub fn idFromName(buf: *[64]u8, name: []const u8) []const u8 {
    var len: usize = 0;
    var dash = false;
    for (name) |char| {
        const lower = std.ascii.toLower(char);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9')) {
            if (dash and len > 0 and len < buf.len) {
                buf[len] = '-';
                len += 1;
            }
            dash = false;
            if (len < buf.len) {
                buf[len] = lower;
                len += 1;
            }
        } else dash = true;
    }
    return buf[0..len];
}

/// The whole pack file for `tokens`. `root` is the directory the pack's
/// assets resolve against; a start button icon inside it is written
/// relative to it (as packs require), one elsewhere is left out.
pub fn write(a: A, out: *std.ArrayList(u8), meta: Meta, tokens: Theme, carried_text: []const u8, root: []const u8) !void {
    try out.appendSlice(a, "[meta]\nformat = 1\n");
    inline for (.{ "id", "name", "version", "author", "license", "description" }) |field| {
        const value = @field(meta, field);
        if (value.len > 0 and plainText(value)) {
            try out.appendSlice(a, field ++ " = \"");
            try out.appendSlice(a, value);
            try out.appendSlice(a, "\"\n");
        }
    }
    var values = tokens;
    const icon = values.start_button_icon;
    values.start_button_icon = "";
    try theme.writeInto(a, out, values);
    if (icon.len > 0 and root.len > 0 and std.mem.startsWith(u8, icon, root) and icon.len > root.len + 1 and icon[root.len] == '/') {
        try out.appendSlice(a, "start_button_icon = \"");
        try out.appendSlice(a, icon[root.len + 1 ..]);
        try out.appendSlice(a, "\"\n");
    }
    if (carried_text.len > 0) {
        try out.append(a, '\n');
        try out.appendSlice(a, carried_text);
    }
}

/// `<userDir>/<id>`.
pub fn userPackDir(a: A, env: std.process.Environ, id: []const u8) ![]const u8 {
    if (!theme_pack.validId(id)) return error.InvalidPackId;
    return std.fs.path.join(a, &.{ try theme_pack.userDir(a, env), id });
}

/// Writes `text` as `<userDir>/<id>/theme.toml` (replaced atomically). The
/// first save of a pack opened from another directory (`from_root`) copies
/// that pack's other files (wallpapers, icons) along, so its `[assets]`
/// still resolve. Returns the pack's directory.
pub fn save(a: A, io: Io, env: std.process.Environ, id: []const u8, text: []const u8, from_root: []const u8) ![]const u8 {
    const dir_path = try userPackDir(a, env, id);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    if (from_root.len > 0 and !std.mem.eql(u8, from_root, dir_path)) copyAssets(io, from_root, dir_path) catch |err| {
        std.log.warn("theme editor: could not copy the assets of {s}: {s}", .{ from_root, @errorName(err) });
    };
    const file = try std.fs.path.join(a, &.{ dir_path, "theme.toml" });
    const temporary = try std.fmt.allocPrint(a, "{s}.new", .{file});
    try cwd.writeFile(io, .{ .sub_path = temporary, .data = text });
    errdefer cwd.deleteFile(io, temporary) catch {};
    try Io.Dir.rename(cwd, temporary, cwd, file, io);
    return dir_path;
}

/// Copies regular files and directories under `from` into `to`, except
/// `theme.toml` and anything already there. Symlinks are skipped, as
/// packs refuse them.
pub fn copyAssets(io: Io, from: []const u8, to: []const u8) !void {
    var source = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer source.close(io);
    var target = try Io.Dir.cwd().openDir(io, to, .{});
    defer target.close(io);
    try copyTree(io, source, target, 0, true);
}

fn copyTree(io: Io, source: Io.Dir, target: Io.Dir, depth: u8, top: bool) !void {
    if (depth > 8) return;
    var entries = source.iterate();
    while (try entries.next(io)) |entry| {
        if (top and std.mem.eql(u8, entry.name, "theme.toml")) continue;
        switch (entry.kind) {
            .file => {
                if (target.access(io, entry.name, .{})) |_| continue else |_| {}
                try Io.Dir.copyFile(source, entry.name, target, entry.name, io, .{});
            },
            .directory => {
                try target.createDirPath(io, entry.name);
                var child_source = try source.openDir(io, entry.name, .{ .iterate = true });
                defer child_source.close(io);
                var child_target = try target.openDir(io, entry.name, .{});
                defer child_target.close(io);
                try copyTree(io, child_source, child_target, depth + 1, false);
            },
            else => {},
        }
    }
}

/// Removes a pack the user installed. Refuses any other directory.
pub fn delete(a: A, io: Io, env: std.process.Environ, id: []const u8) !void {
    const dir_path = try userPackDir(a, env, id);
    try Io.Dir.cwd().deleteTree(io, dir_path);
}

/// The ID of the active theme in `config.toml` (`[theme] base`), or null.
pub fn activeBase(a: A, io: Io, config_path: []const u8) ?[]const u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, config_path, a, .limited(1 << 20)) catch return null;
    var in_theme = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = theme.stripComment(std.mem.trim(u8, raw, " \t\r"));
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_theme = std.mem.eql(u8, line, "[theme]");
            continue;
        }
        if (!in_theme) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..equals], " \t"), "base")) continue;
        const value = theme.unquote(std.mem.trim(u8, line[equals + 1 ..], " \t")) catch return null;
        return if (theme_pack.validId(value)) value else null;
    }
    return null;
}

/// Parses an edited pack text (the TOML drawer). On an error, `line` names
/// the first line the parser rejects.
pub fn parseText(a: A, bytes: []const u8, fallback_id: []const u8, root: []const u8, line: *usize) !theme_pack.Pack {
    line.* = 0;
    return theme_pack.parse(a, bytes, fallback_id, root) catch |err| {
        // Grow the text a line at a time until it first fails.
        var end: usize = 0;
        var number: usize = 0;
        while (end < bytes.len) {
            number += 1;
            end = if (std.mem.indexOfScalarPos(u8, bytes, end, '\n')) |at| at + 1 else bytes.len;
            if (theme_pack.parse(a, bytes[0..end], fallback_id, root)) |_| {} else |_| {
                line.* = number;
                break;
            }
        }
        return err;
    };
}

test "a written pack reads back with its meta, tokens and carried sections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "[meta]\nformat = 1\nid = \"old\"\nname = \"Old\"\n[theme]\naccent = \"#ff0000\"\n[layout]\ndock_position = \"left\"\n\n[assets]\ncolor_scheme = \"dark\"\n";
    const kept = try carried(a, source);
    try std.testing.expectEqualStrings("[layout]\ndock_position = \"left\"\n\n[assets]\ncolor_scheme = \"dark\"\n", kept);
    var tokens = (try theme_pack.parse(a, source, "old", "")).tokens;
    tokens.relief_depth = 2;
    tokens.start_button_icon = "/packs/old/logo.svg";
    var out: std.ArrayList(u8) = .empty;
    try write(a, &out, .{ .id = "new-one", .name = "New one", .author = "Me" }, tokens, kept, "/packs/old");
    const back = try theme_pack.parse(a, out.items, "x", "/packs/new-one");
    try std.testing.expectEqualStrings("new-one", back.id);
    try std.testing.expectEqualStrings("New one", back.name);
    try std.testing.expectEqualStrings("Me", back.author);
    try std.testing.expectEqual(@as(f32, 2), back.tokens.relief_depth);
    try std.testing.expectEqualStrings("/packs/new-one/logo.svg", back.tokens.start_button_icon);
    try std.testing.expect(back.color_scheme.?);
    try std.testing.expectEqualStrings("left", @tagName(back.layout.dock_position.?));
}

test "pack IDs from names" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("amber-dusk-2", idFromName(&buf, "  Amber Dusk (2)"));
    try std.testing.expectEqualStrings("", idFromName(&buf, "!!"));
    try std.testing.expect(theme_pack.validId(idFromName(&buf, "Ünïcode Théme")));
}

test "saving writes only the user's pack directory and copies assets once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "system/gold/wallpapers");
    try tmp.dir.writeFile(io, .{ .sub_path = "system/gold/theme.toml", .data = "[theme]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "system/gold/wallpapers/gold.png", .data = "png" });
    const data = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}/data", .{root}, 0);
    const entries = [_:null]?[*:0]const u8{data.ptr};
    const env: std.process.Environ = .{ .block = .{ .slice = &entries } };
    const from = try std.fs.path.join(a, &.{ root, "system/gold" });
    const dir = try save(a, io, env, "my-gold", "[meta]\nformat = 1\nid = \"my-gold\"\nname = \"Mine\"\n", from);
    try std.testing.expect(std.mem.endsWith(u8, dir, "data/rediwm/themes/my-gold"));
    _ = try tmp.dir.statFile(io, "data/rediwm/themes/my-gold/wallpapers/gold.png", .{});
    const pack = (try theme_pack.find(a, io, env, "/nonexistent/config.toml", "my-gold")).?;
    try std.testing.expect(pack.user_installed);
    try std.testing.expectEqualStrings("Mine", pack.name);
    try std.testing.expectError(error.InvalidPackId, save(a, io, env, "../escape", "", ""));
    try delete(a, io, env, "my-gold");
    try std.testing.expect((try theme_pack.find(a, io, env, "/nonexistent/config.toml", "my-gold")) == null);
}

test "parse errors name their line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var line: usize = 0;
    try std.testing.expectError(error.InvalidRelief, parseText(arena.allocator(), "[meta]\nformat = 1\n[theme]\nbutton_relief = \"up\"\naccent = \"#fff\"\n", "x", "", &line));
    try std.testing.expectEqual(@as(usize, 4), line);
}

test "the active base is read from config.toml" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[compositor]\nbase = \"no\"\n[theme] # look\nbase = \"amber-dusk\" # chosen\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", arena.allocator());
    try std.testing.expectEqualStrings("amber-dusk", activeBase(arena.allocator(), io, path).?);
}
