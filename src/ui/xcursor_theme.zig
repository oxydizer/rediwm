//! Xcursor search order and a per-window cache. Discover the inheritance
//! chain once, then decode only the names a client uses.
const std = @import("std");
const c = @import("c_gfx");
const key_file = @import("key_file");
const xcursor = @import("xcursor.zig");
const Allocator = std.mem.Allocator;
const Theme = @This();

pub const default_path = "~/.local/share/icons:~/.icons:/usr/local/share/icons:/usr/share/icons:/usr/share/pixmaps";
pub const system_theme = "default";
const max_roots = 32;
const max_themes = 16;
const max_names = 64;
const max_index_bytes = 64 << 10;

allocator: Allocator,
size: u32,
directories: std.ArrayList([]const u8) = .empty,
cache: std.StringHashMapUnmanaged(?xcursor.Cursor) = .empty,
pixel_budget: usize = xcursor.max_file_bytes,

pub const Options = struct {
    name: []const u8 = system_theme,
    path: []const u8 = default_path,
    home: []const u8 = "",
    size: u32 = 24,
    // Explicit live requests may decline the implicit system fallback.
    include_default_fallback: bool = true,

    pub fn environment() Options {
        return .{
            .name = env("XCURSOR_THEME") orelse system_theme,
            .path = env("XCURSOR_PATH") orelse default_path,
            .home = env("HOME") orelse "",
            .size = std.fmt.parseInt(u32, env("XCURSOR_SIZE") orelse "", 10) catch 24,
        };
    }

    fn env(key: [*:0]const u8) ?[]const u8 {
        return std.mem.span(std.c.getenv(key) orelse return null);
    }
};

pub fn init(a: Allocator, options: Options) !Theme {
    var theme: Theme = .{ .allocator = a, .size = std.math.clamp(options.size, 1, 256) };
    errdefer theme.deinit();

    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var search: Search = .{ .theme = &theme, .arena = scratch.allocator() };
    var paths = std.mem.tokenizeScalar(u8, options.path, ':');
    while (paths.next()) |raw| {
        if (search.root_count == max_roots) break;
        if (raw.len >= std.fs.max_path_bytes) continue;
        const root = if (std.mem.eql(u8, raw, "~") or std.mem.startsWith(u8, raw, "~/")) blk: {
            if (options.home.len == 0 or options.home.len + raw.len >= std.fs.max_path_bytes) continue;
            break :blk try std.mem.concat(search.arena, u8, &.{ options.home, raw[1..] });
        } else raw;
        search.roots[search.root_count] = root;
        search.root_count += 1;
    }
    try search.visit(options.name);
    if (options.include_default_fallback) try search.visit(system_theme);
    return theme;
}

pub fn deinit(self: *Theme) void {
    const a = self.allocator;
    for (self.directories.items) |dir| a.free(dir);
    self.directories.deinit(a);
    var entries = self.cache.iterator();
    while (entries.next()) |entry| {
        a.free(entry.key_ptr.*);
        if (entry.value_ptr.*) |cursor| cursor.deinit(a);
    }
    self.cache.deinit(a);
}

fn validName(name: []const u8) bool {
    return name.len > 0 and name.len <= 255 and std.mem.indexOfAny(u8, name, "/\x00") == null and
        !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

const Search = struct {
    theme: *Theme,
    arena: Allocator,
    roots: [max_roots][]const u8 = undefined,
    root_count: usize = 0,
    seen: [max_themes][]const u8 = undefined,
    count: usize = 0,

    fn visit(self: *Search, name: []const u8) Allocator.Error!void {
        if (!validName(name) or self.count == max_themes) return;
        for (self.seen[0..self.count]) |other| if (std.mem.eql(u8, name, other)) return;
        self.seen[self.count] = name;
        self.count += 1;

        // Search every root for this theme before following its first
        // Inherits list. An index-only "default" is common.
        var inherits: ?[]const u8 = null;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        for (self.roots[0..self.root_count]) |root| {
            const dir = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}/cursors", .{ root, name }, 0) catch continue;
            var stat: c.struct_stat = undefined;
            if (c.stat(dir.ptr, &stat) == 0 and stat.st_mode & std.c.S.IFMT == std.c.S.IFDIR) {
                const a = self.theme.allocator;
                try self.theme.directories.ensureUnusedCapacity(a, 1);
                self.theme.directories.appendAssumeCapacity(try a.dupe(u8, dir));
            }
            if (inherits != null) continue;
            const index = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}/index.theme", .{ root, name }, 0) catch continue;
            const file = xcursor.File.open(index.ptr, max_index_bytes) catch continue;
            defer file.close();
            const content = try self.theme.allocator.alloc(u8, file.length);
            defer self.theme.allocator.free(content);
            file.read(0, content) catch continue;
            if (key_file.get(content, "Icon Theme", "Inherits")) |list| {
                inherits = try self.arena.dupe(u8, list);
            }
        }
        var parents = std.mem.tokenizeAny(u8, inherits orelse return, ",;:");
        while (parents.next()) |parent| {
            if (self.count == max_themes) break;
            try self.visit(std.mem.trim(u8, parent, " \t"));
        }
    }
};

/// Borrowed until deinit. Cache misses too so switching between a missing
/// shape and the arrow does not repeatedly visit the filesystem.
pub fn get(self: *Theme, name: []const u8) ?xcursor.Cursor {
    if (!validName(name)) return null;
    if (self.cache.get(name)) |cached| return cached;
    if (self.cache.count() >= max_names) return null;
    const a = self.allocator;
    self.cache.ensureUnusedCapacity(a, 1) catch return null;
    const key = a.dupe(u8, name) catch return null;
    const cursor = self.find(name);
    self.cache.putAssumeCapacity(key, cursor);
    return cursor;
}

fn find(self: *Theme, name: []const u8) ?xcursor.Cursor {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (self.directories.items) |directory| {
        var names = std.mem.tokenizeScalar(u8, aliases.get(name) orelse "", ' ');
        var candidate = name;
        while (true) {
            const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ directory, candidate }, 0) catch break;
            if (xcursor.load(self.allocator, path.ptr, self.size, self.pixel_budget)) |cursor| {
                for (cursor.frames) |frame| self.pixel_budget -= frame.pixels.len * @sizeOf(u32);
                return cursor;
            } else |_| {}
            candidate = names.next() orelse break;
        }
    }
    return null;
}

// Old X11-only themes may not provide the cursor-shape-v1 names, even as
// symlinks. Prefer the current theme's equivalent to an inherited shape.
const aliases = std.StaticStringMap([]const u8).initComptime(.{
    .{ "default", "left_ptr arrow" },
    .{ "pointer", "hand2 hand1 pointing_hand" },
    .{ "text", "xterm" },
    .{ "wait", "watch" },
    .{ "progress", "left_ptr_watch" },
    .{ "crosshair", "cross" },
    .{ "grab", "openhand" },
    .{ "grabbing", "closedhand" },
    .{ "move", "fleur" },
    .{ "not-allowed", "crossed_circle" },
    .{ "help", "question_arrow" },
    .{ "n-resize", "top_side" },
    .{ "s-resize", "bottom_side" },
    .{ "e-resize", "right_side" },
    .{ "w-resize", "left_side" },
    .{ "ne-resize", "top_right_corner" },
    .{ "nw-resize", "top_left_corner" },
    .{ "se-resize", "bottom_right_corner" },
    .{ "sw-resize", "bottom_left_corner" },
    .{ "col-resize", "sb_h_double_arrow h_double_arrow" },
    .{ "row-resize", "sb_v_double_arrow v_double_arrow" },
    .{ "ew-resize", "h_double_arrow sb_h_double_arrow" },
    .{ "ns-resize", "v_double_arrow sb_v_double_arrow" },
    .{ "nesw-resize", "fd_double_arrow" },
    .{ "nwse-resize", "bd_double_arrow" },
});
