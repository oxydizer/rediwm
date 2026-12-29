//! Versioned, bounded workspace snapshots. No compositor or scene dependencies.
const std = @import("std");
pub const Geometry = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Canvas = struct {
    geometry: Geometry,
    zoom_index: usize = 0,
    maximized: bool = false,
    tile: ?[]const u8 = null,
    fullscreen: bool = false,
    maximize_restore: ?Geometry = null,
    tile_restore: ?Geometry = null,
    fullscreen_restore: ?Geometry = null,
};
pub const Reinsert = struct {
    anchor: u64,
    /// Written by versions with compositor window tab groups: the anchor was a
    /// group, which no window matches now.
    group: bool = false,
    axis: enum { horizontal, vertical } = .horizontal,
    ratio: f64 = 0.5,
    before: bool = false,
};
pub const Window = struct {
    app_id: []const u8,
    title: []const u8 = "",
    backend: []const u8 = "xdg",
    instance: []const u8 = "",
    ordinal: usize = 0,
    workspace: u8,
    order: u64,
    floating: bool = false,
    floating_override: ?bool = null,
    reinsert: ?Reinsert = null,
    geometry: Geometry,
    auto_restore: ?Geometry = null,
    maximize_restore: ?Geometry = null,
    fullscreen_restore: ?Geometry = null,
    tile: ?[]const u8 = null,
    tile_restore: ?Geometry = null,
    maximized: bool = false,
    fullscreen: bool = false,
    minimized: bool = false,
    canvas: ?Canvas = null,
};

/// Transient live identity used to claim a persisted row. Both compositor
/// backends must treat app ID and backend as mandatory and title/instance as
/// preferences, not as authority to reclaim a row. Titles are no longer saved
/// (`withoutTitles`), so a row without one leaves the choice to the instance.
pub const WindowIdentity = struct {
    app_id: []const u8,
    backend: []const u8,
    title: []const u8,
    instance: []const u8,
};
pub const Claim = union(enum) {
    already_claimed,
    unmatched,
    claimed: usize,
};

/// Keep caller-owned matches for the whole restore, including late maps.
/// A successful claim reserves the row immediately; an already admitted
/// live ID never consumes a second row, even if its identity changed.
/// This is the Classic restore policy, shared without scene dependencies.
pub fn claimWindow(windows: []const Window, matches: []?u64, live_id: u64, identity: WindowIdentity) Claim {
    std.debug.assert(windows.len == matches.len);
    for (matches) |id| if (id == live_id) return .already_claimed;
    var found: ?usize = null;
    for (windows, 0..) |saved, index| {
        if (matches[index] != null or !std.mem.eql(u8, saved.app_id, identity.app_id) or !std.mem.eql(u8, saved.backend, identity.backend)) continue;
        if (found == null) found = index;
        if ((saved.title.len == 0 or std.mem.eql(u8, saved.title, identity.title)) and std.mem.eql(u8, saved.instance, identity.instance)) {
            found = index;
            break;
        }
    }
    const index = found orelse return .unmatched;
    matches[index] = live_id;
    return .{ .claimed = index };
}

/// Preorder binary tree. A leaf stores a window's stable insertion ID.
pub const Node = struct {
    id: ?u64 = null,
    /// Written by versions with compositor window tab groups: the leaf held a
    /// group, which no window matches now.
    group: bool = false,
    axis: enum { horizontal, vertical } = .horizontal,
    ratio: f64 = 0.5,
};
/// A scrolling strip's column: its width as a fraction of the screen, and its
/// members (stable insertion IDs, as tree leaves; `group` as in `Node`) with
/// their shares across it.
pub const ColumnMember = struct { id: u64, group: bool = false, weight: f64 = 1 };
pub const Column = struct { width: f64 = 0.5, members: []const ColumnMember = &.{} };
/// How a workspace arranges its windows.
pub const Layout = enum { floating, split, scrolling };
/// The tiled desktop mode a session last used, for switching back from Canvas.
pub const TiledMode = enum {
    tiling,
    scrolling,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !TiledMode {
        const name = try std.json.innerParse([]const u8, a, source, options);
        if (std.mem.eql(u8, name, "workspaces")) return .tiling;
        return std.meta.stringToEnum(TiledMode, name) orelse error.InvalidEnumTag;
    }
};
pub const workspace_count = 32;
pub const slot_count = 2 * workspace_count;
pub const ZoneMode = enum { classic, canvas, tiling, scrolling, master_stack };
pub const Zone = struct {
    mode: ZoneMode,
    wallpaper: ?[]const u8 = null,
    zoom: u8 = 100,
    pan_x: i32 = 0,
    pan_y: i32 = 0,
};
pub const Zones = struct {
    orientation: enum { rows, columns } = .rows,
    first_percent: u8 = 30,
    first_active: bool = false,
    first: Zone = .{ .mode = .scrolling, .zoom = 70 },
    second: Zone = .{ .mode = .tiling },

    /// Live workspaces own their paths independently of the parsed snapshot.
    pub fn clone(pair: Zones, a: std.mem.Allocator) !Zones {
        var copy = pair;
        if (pair.first.wallpaper) |path| copy.first.wallpaper = try a.dupe(u8, path);
        errdefer if (copy.first.wallpaper) |path| a.free(path);
        if (pair.second.wallpaper) |path| copy.second.wallpaper = try a.dupe(u8, path);
        return copy;
    }

    pub fn deinit(pair: Zones, a: std.mem.Allocator) void {
        if (pair.first.wallpaper) |path| a.free(path);
        if (pair.second.wallpaper) |path| a.free(path);
    }
};
pub const Workspace = struct {
    zones: ?Zones = null,
    id: u8,
    /// Version 2 only: false is a floating workspace.
    automatic: ?bool = null,
    /// The workspace's own choice; absent, it follows the desktop mode.
    layout: ?Layout = null,
    output: []const u8 = "",
    visible: bool = false,
    focus_order: ?u64 = null,
    nodes: []const Node = &.{},
    columns: []const Column = &.{},
    /// Where the strip was scrolled to, from its leading edge.
    view: f64 = 0,
};
pub const Camera = struct { offset_x: f64 = 0, offset_y: f64 = 0, zoom_index: usize = 0 };
pub const Bounds = struct { max_x: f64 = 0, max_y: f64 = 0, origin_x: f64 = 0, origin_y: f64 = 0, width: f64 = 0, height: f64 = 0 };
pub const Saved = struct {
    version: u32 = 3,
    mode: ?TiledMode = null,
    camera: Camera = .{},
    bounds: Bounds = .{},
    workspaces: []const Workspace,
    windows: []const Window,
};
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Saved) {
    // Fields this version no longer writes (a window's tab group) are skipped,
    // not a reason to lose the whole layout.
    return parseKnown(a, bytes, true);
}

/// An importer that cannot represent unknown fields must refuse them.
/// Classic keeps its existing backward-compatible reader above.
pub fn parseStrict(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Saved) {
    return parseKnown(a, bytes, false);
}

fn parseKnown(a: std.mem.Allocator, bytes: []const u8, ignore_unknown_fields: bool) !std.json.Parsed(Saved) {
    var parsed = try std.json.parseFromSlice(Saved, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = ignore_unknown_fields });
    errdefer parsed.deinit();
    const saved = &parsed.value;
    if (saved.version != 2 and saved.version != 3 and saved.version != 4) return error.UnsupportedLayoutVersion;
    if (saved.version == 2) {
        // Version 2 knew only automatic tiling (now split) and floating.
        const workspaces = try parsed.arena.allocator().dupe(Workspace, saved.workspaces);
        for (workspaces) |*w| {
            if (w.automatic == false) w.layout = .floating;
            w.automatic = null;
        }
        saved.workspaces = workspaces;
    }
    const limit: usize = if (saved.version == 4) slot_count else workspace_count;
    if (saved.workspaces.len > limit or saved.windows.len > 4096) return error.InvalidLayout;
    if (!std.math.isFinite(saved.camera.offset_x) or !std.math.isFinite(saved.camera.offset_y)) return error.InvalidLayout;
    inline for (@typeInfo(Bounds).@"struct".field_names) |name| if (!std.math.isFinite(@field(saved.bounds, name))) return error.InvalidLayout;
    var seen: [slot_count]bool = @splat(false);
    var paired: [workspace_count]bool = @splat(false);
    for (saved.workspaces) |w| {
        if (w.id == 0 or w.id > limit or seen[w.id - 1] or w.nodes.len > 8191) return error.InvalidLayout;
        seen[w.id - 1] = true;
        if (w.zones) |pair| {
            if (saved.version != 4 or w.id > workspace_count or pair.first_percent < 15 or pair.first_percent > 85) return error.InvalidLayout;
            paired[w.id - 1] = true;
            for ([_]Zone{ pair.first, pair.second }) |zone| {
                if (zone.wallpaper) |path| if (!std.fs.path.isAbsolute(path) or path.len > std.fs.max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidLayout;
                if (zone.zoom < 50 or zone.zoom > 150 or @abs(zone.pan_x) > 1 << 20 or @abs(zone.pan_y) > 1 << 20) return error.InvalidLayout;
            }
        }
        if (w.id > workspace_count and w.visible) return error.InvalidLayout;
        for (w.nodes, 0..) |node, index| if (node.id) |id| {
            for (w.nodes[0..index]) |prior| if (prior.id == id and prior.group == node.group) return error.InvalidLayout;
        };
        var cursor: usize = 0;
        if (w.nodes.len > 0) try validateTree(w.nodes, &cursor, 0);
        if (cursor != w.nodes.len) return error.InvalidLayout;
        try validateColumns(w);
    }
    for (paired, seen[workspace_count..]) |has_pair, has_companion| if (has_pair != has_companion) return error.InvalidLayout;
    for (saved.windows, 0..) |w, i| {
        if (w.workspace == 0 or w.workspace > limit or !seen[w.workspace - 1] or w.order == 0 or w.order == std.math.maxInt(u64) or !validGeometry(w.geometry)) return error.InvalidLayout;
        if (w.app_id.len > 4096 or w.title.len > 16384) return error.InvalidLayout;
        for (saved.windows[0..i]) |previous| if (previous.order == w.order) return error.InvalidLayout;
        if (w.reinsert) |reinsert| if (reinsert.anchor == 0 or !std.math.isFinite(reinsert.ratio) or reinsert.ratio < 0.05 or reinsert.ratio > 0.95) return error.InvalidLayout;
        if (w.auto_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
        if (w.maximize_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
        if (w.fullscreen_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
        if (w.tile_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
        if (w.canvas) |canvas| {
            if (!validGeometry(canvas.geometry)) return error.InvalidLayout;
            if (canvas.maximize_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
            if (canvas.tile_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
            if (canvas.fullscreen_restore) |restore| if (!validGeometry(restore)) return error.InvalidLayout;
        }
    }
    return parsed;
}
fn validateColumns(w: Workspace) !void {
    if (w.columns.len > 4096 or !std.math.isFinite(w.view) or w.view < 0 or w.view > (1 << 28)) return error.InvalidLayout;
    for (w.columns, 0..) |column, index| {
        if (!std.math.isFinite(column.width) or column.width < 0.05 or column.width > 1 or column.members.len == 0 or column.members.len > 4096) return error.InvalidLayout;
        for (column.members, 0..) |member, i| {
            if (member.id == 0 or !std.math.isFinite(member.weight) or member.weight < 0.05 or member.weight > 20) return error.InvalidLayout;
            for (w.columns[0 .. index + 1], 0..) |earlier, earlier_index| for (earlier.members[0..if (earlier_index == index) i else earlier.members.len]) |prior| {
                if (prior.id == member.id and prior.group == member.group) return error.InvalidLayout;
            };
        }
    }
}
fn validGeometry(geometry: Geometry) bool {
    return geometry.width > 0 and geometry.height > 0 and geometry.width <= 65536 and geometry.height <= 65536 and @abs(@as(i64, geometry.x)) < (1 << 28) and @abs(@as(i64, geometry.y)) < (1 << 28);
}
fn validateTree(nodes: []const Node, cursor: *usize, depth: usize) !void {
    if (cursor.* >= nodes.len or depth > 128) return error.InvalidLayout;
    const node = nodes[cursor.*];
    cursor.* += 1;
    if (node.id) |id| {
        if (id == 0) return error.InvalidLayout;
        return;
    }
    if (!std.math.isFinite(node.ratio) or node.ratio < 0.05 or node.ratio > 0.95) return error.InvalidLayout;
    try validateTree(nodes, cursor, depth + 1);
    try validateTree(nodes, cursor, depth + 1);
}

/// Writes a snapshot without the fields that are absent by default.
pub fn stringify(a: std.mem.Allocator, saved: Saved) ![]u8 {
    return std.json.Stringify.valueAlloc(a, saved, .{ .emit_null_optional_fields = false });
}

/// A layout saved before titles were left out, without them; null if it has
/// none or is no such layout. Everything else keeps its value, known or not.
pub fn withoutTitles(a: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const windows = parsed.value.object.get("windows") orelse return null;
    if (windows != .array) return null;
    var found = false;
    for (windows.array.items) |*window| {
        if (window.* != .object) continue;
        const title = window.object.getPtr("title") orelse continue;
        if (title.* == .string and title.string.len == 0) continue;
        title.* = .{ .string = "" };
        found = true;
    }
    return if (found) try std.json.Stringify.valueAlloc(a, parsed.value, .{}) else null;
}

test "titles leave an older layout, and nothing else does" {
    const a = std.testing.allocator;
    const old = "{\"version\":3,\"later\":[1,2.5],\"windows\":[{\"app_id\":\"web\",\"title\":\"Private page\",\"order\":9007199254740993},{\"app_id\":\"b\"}]}";
    const new = (try withoutTitles(a, old)).?;
    defer a.free(new);
    try std.testing.expectEqualStrings("{\"version\":3,\"later\":[1,2.5],\"windows\":[{\"app_id\":\"web\",\"title\":\"\",\"order\":9007199254740993},{\"app_id\":\"b\"}]}", new);
    for ([_][]const u8{ new, "[[window]]\napp_id = \"a\"\n", "{\"windows\":", "{}", "[]", "" }) |bytes|
        try std.testing.expectEqual(@as(?[]u8, null), try withoutTitles(a, bytes));
}

test "windows of one app without saved titles are matched by instance, then in order" {
    const windows = [_]Window{
        .{ .app_id = "term", .backend = "xwayland", .instance = "one", .workspace = 1, .order = 1, .geometry = .{ .x = 0, .y = 0, .width = 9, .height = 9 } },
        .{ .app_id = "term", .backend = "xwayland", .instance = "two", .workspace = 1, .order = 2, .geometry = .{ .x = 0, .y = 0, .width = 9, .height = 9 } },
        .{ .app_id = "web", .workspace = 1, .order = 3, .geometry = .{ .x = 0, .y = 0, .width = 9, .height = 9 } },
        .{ .app_id = "web", .workspace = 2, .order = 4, .geometry = .{ .x = 0, .y = 0, .width = 9, .height = 9 } },
    };
    var matches: [4]?u64 = @splat(null);
    try std.testing.expectEqual(Claim{ .claimed = 1 }, claimWindow(&windows, &matches, 21, .{ .app_id = "term", .backend = "xwayland", .title = "any", .instance = "two" }));
    try std.testing.expectEqual(Claim{ .claimed = 2 }, claimWindow(&windows, &matches, 22, .{ .app_id = "web", .backend = "xdg", .title = "any", .instance = "" }));
    try std.testing.expectEqual(Claim{ .claimed = 3 }, claimWindow(&windows, &matches, 23, .{ .app_id = "web", .backend = "xdg", .title = "other", .instance = "" }));
}

test "hybrid workspace snapshots require a bounded view and a companion slot" {
    const a = std.testing.allocator;
    const start = "{\"version\":4,\"windows\":[],\"workspaces\":[";
    const primary = "{\"id\":1,\"zones\":{}}";
    const companion = "{\"id\":33}";
    try std.testing.expectError(error.InvalidLayout, parse(a, start ++ primary ++ "]}"));
    try std.testing.expectError(error.InvalidLayout, parse(a, start ++ companion ++ "]}"));
    try std.testing.expectError(error.InvalidLayout, parse(a, start ++ "{\"id\":1,\"zones\":{\"first\":{\"mode\":\"canvas\",\"zoom\":0}}}," ++ companion ++ "]}"));
    var saved = try parse(a, start ++ companion ++ "," ++ primary ++ "]}");
    defer saved.deinit();
    try std.testing.expectEqual(@as(u8, 70), saved.value.workspaces[1].zones.?.first.zoom);
}

test "workspace saves reject unsupported versions and malformed trees" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedLayoutVersion, parse(a, "{\"version\":5,\"workspaces\":[],\"windows\":[]}"));
    try std.testing.expectError(error.InvalidLayout, parse(a, "{\"workspaces\":[{\"id\":1,\"nodes\":[{}]}],\"windows\":[]}"));
    var valid = try parse(a, "{\"workspaces\":[{\"id\":2,\"nodes\":[{}, {\"id\":1}, {\"id\":2}]}],\"windows\":[]}");
    defer valid.deinit();
    try std.testing.expectEqual(@as(usize, 3), valid.value.workspaces[0].nodes.len);
}

test "workspace saves from versions with window tab groups still load" {
    const a = std.testing.allocator;
    const window = "{\"app_id\":\"tab-app\",\"workspace\":1,\"order\":3,\"group\":7,\"tab_active\":false,\"geometry\":{\"x\":0,\"y\":0,\"width\":10,\"height\":10}}";
    var saved = try parse(a, "{\"workspaces\":[{\"id\":1,\"nodes\":[{\"id\":7,\"group\":true}]}],\"windows\":[" ++ window ++ "]}");
    defer saved.deinit();
    try std.testing.expectEqual(@as(u64, 3), saved.value.windows[0].order);
    try std.testing.expect(saved.value.workspaces[0].nodes[0].group);
}

test "version 2 automatic maps to the mode's layout or floating" {
    const a = std.testing.allocator;
    var old = try parse(a, "{\"version\":2,\"workspaces\":[{\"id\":1,\"automatic\":false},{\"id\":2}],\"windows\":[]}");
    defer old.deinit();
    try std.testing.expectEqual(@as(?Layout, .floating), old.value.workspaces[0].layout);
    try std.testing.expectEqual(@as(?Layout, null), old.value.workspaces[1].layout);
    try std.testing.expectEqual(@as(?TiledMode, null), old.value.mode);
    var legacy_mode = try parse(a, "{\"version\":3,\"mode\":\"workspaces\",\"workspaces\":[],\"windows\":[]}");
    defer legacy_mode.deinit();
    try std.testing.expectEqual(@as(?TiledMode, .tiling), legacy_mode.value.mode);
    const renamed = try stringify(a, legacy_mode.value);
    defer a.free(renamed);
    try std.testing.expect(std.mem.indexOf(u8, renamed, "\"mode\":\"tiling\"") != null);
    const bytes = try stringify(a, .{ .mode = .scrolling, .workspaces = &.{ .{ .id = 1, .layout = .scrolling }, .{ .id = 2 } }, .windows = &.{} });
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "automatic") == null);
    var new = try parse(a, bytes);
    defer new.deinit();
    try std.testing.expectEqual(@as(u32, 3), new.value.version);
    try std.testing.expectEqual(@as(?TiledMode, .scrolling), new.value.mode);
    try std.testing.expectEqual(@as(?Layout, .scrolling), new.value.workspaces[0].layout);
    try std.testing.expectEqual(@as(?Layout, null), new.value.workspaces[1].layout);
    // Strips: widths in range, each member once.
    var strip = try parse(a, "{\"version\":3,\"workspaces\":[{\"id\":1,\"view\":40,\"columns\":[{\"width\":0.5,\"members\":[{\"id\":1},{\"id\":2,\"weight\":2}]}]}],\"windows\":[]}");
    defer strip.deinit();
    try std.testing.expectEqual(@as(f64, 2), strip.value.workspaces[0].columns[0].members[1].weight);
    try std.testing.expectError(error.InvalidLayout, parse(a, "{\"workspaces\":[{\"id\":1,\"columns\":[{\"width\":0.5,\"members\":[{\"id\":1}]},{\"members\":[{\"id\":1}]}]}],\"windows\":[]}"));
    try std.testing.expectError(error.InvalidLayout, parse(a, "{\"workspaces\":[{\"id\":1,\"columns\":[{\"width\":1.5,\"members\":[{\"id\":1}]}]}],\"windows\":[]}"));
}

pub const LegacyWindow = struct {
    app_id: []const u8 = "",
    x: i32 = 0,
    y: i32 = 0,
    zoom_index: usize = 0,
};
/// Unversioned canvas TOML from earlier releases. Retain its coordinate/zoom
/// semantics; old width/height described chrome rather than client geometry.
pub fn parseLegacy(a: std.mem.Allocator, bytes: []const u8) ![]const LegacyWindow {
    var list: std.ArrayList(LegacyWindow) = .empty;
    errdefer list.deinit(a);
    var current: LegacyWindow = .{};
    var have = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "[[window]]")) {
            if (have) try list.append(a, current);
            current = .{};
            have = false;
            continue;
        }
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        if (std.mem.eql(u8, key, "app_id")) {
            const unquoted = try @import("ui").theme.unquote(value);
            current.app_id = try a.dupe(u8, unquoted);
            have = true;
        } else if (std.mem.eql(u8, key, "x")) current.x = try std.fmt.parseInt(i32, value, 10) else if (std.mem.eql(u8, key, "y")) current.y = try std.fmt.parseInt(i32, value, 10) else if (std.mem.eql(u8, key, "zoom_index")) current.zoom_index = try std.fmt.parseInt(usize, value, 10);
    }
    if (have) try list.append(a, current);
    return list.toOwnedSlice(a);
}

/// The saved rows of a flat (non-workspace) layout, each claimable by one window.
/// Reads both the legacy `[[window]]` TOML and the canvas rows of a workspace
/// snapshot. No compositor dependencies: the startup restore keeps one of these
/// for its whole run (session/layout_autosave.zig).
pub const Flat = struct {
    rows: []Row,

    pub const Row = struct {
        app_id: []const u8,
        x: i32,
        y: i32,
        /// Only canvas rows of a workspace snapshot carry a size; legacy rows
        /// restore position and zoom.
        geometry: ?Geometry = null,
        zoom_index: usize = 0,
        claimed: bool = false,
    };

    /// `a` owns the result (it is meant to be an arena).
    pub fn fromBytes(a: std.mem.Allocator, bytes: []const u8) !Flat {
        var rows: std.ArrayList(Row) = .empty;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, bytes, " \t\r\n"), "{")) {
            var saved = try parse(a, bytes);
            defer saved.deinit();
            for (saved.value.windows) |window| {
                const canvas = window.canvas orelse continue;
                try rows.append(a, .{
                    .app_id = try a.dupe(u8, window.app_id),
                    .x = canvas.geometry.x,
                    .y = canvas.geometry.y,
                    .geometry = canvas.geometry,
                    .zoom_index = canvas.zoom_index,
                });
            }
        } else for (try parseLegacy(a, bytes)) |window| {
            try rows.append(a, .{ .app_id = window.app_id, .x = window.x, .y = window.y, .zoom_index = window.zoom_index });
        }
        return .{ .rows = try rows.toOwnedSlice(a) };
    }

    /// The first unclaimed row for `app_id`, marked claimed: separate windows of
    /// one app get their rows in saved order, and never the same row twice.
    pub fn claim(self: *Flat, app_id: []const u8) ?*const Row {
        for (self.rows) |*row| {
            if (row.claimed or !std.mem.eql(u8, row.app_id, app_id)) continue;
            row.claimed = true;
            return row;
        }
        return null;
    }

    /// Whether some row has not found its window yet.
    pub fn pending(self: *const Flat) bool {
        for (self.rows) |row| if (!row.claimed) return true;
        return false;
    }
};

test "flat layout rows are claimed once, in order, per app" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var flat = try Flat.fromBytes(arena.allocator(), "[[window]]\napp_id = \"a\"\nx = 1\n[[window]]\napp_id = \"b\"\nx = 2\n[[window]]\napp_id = \"a\"\nx = 3\n");
    try std.testing.expectEqual(@as(usize, 3), flat.rows.len);
    try std.testing.expect(flat.pending());
    try std.testing.expectEqual(@as(i32, 1), flat.claim("a").?.x);
    try std.testing.expectEqual(@as(i32, 3), flat.claim("a").?.x);
    try std.testing.expect(flat.claim("a") == null);
    try std.testing.expect(flat.claim("missing") == null);
    try std.testing.expect(flat.pending());
    try std.testing.expectEqual(@as(i32, 2), flat.claim("b").?.x);
    try std.testing.expect(!flat.pending());
}

test "flat layout reads canvas rows of a workspace snapshot and skips the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"workspaces":[{"id":1,"nodes":[]}],"windows":[
        \\{"app_id":"x","workspace":1,"order":1,"geometry":{"x":0,"y":0,"width":9,"height":9},
        \\ "canvas":{"geometry":{"x":10,"y":20,"width":300,"height":200},"zoom_index":2}},
        \\{"app_id":"y","workspace":1,"order":2,"geometry":{"x":0,"y":0,"width":9,"height":9}}]}
    ;
    var flat = try Flat.fromBytes(arena.allocator(), json);
    try std.testing.expectEqual(@as(usize, 1), flat.rows.len);
    const row = flat.claim("x").?;
    try std.testing.expectEqual(@as(i32, 20), row.y);
    try std.testing.expectEqual(@as(i32, 300), row.geometry.?.width);
    try std.testing.expectEqual(@as(usize, 2), row.zoom_index);
}

test "legacy layout keeps separate occurrences of an app" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parseLegacy(arena.allocator(), "[[window]]\napp_id = \"app\"\nx = 10\n[[window]]\napp_id = \"app\"\nx = 20\n");
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(i32, 20), rows[1].x);
}

// The live IDs intentionally differ from saved stable orders. A second map
// of the same live ID must not consume another occurrence.
test "saved window claim uses exact identity before saved insertion fallback" {
    const a = std.testing.allocator;
    const bytes =
        \\{"workspaces":[{"id":1},{"id":2}],"windows":[
        \\ {"app_id":"editor","backend":"xdg","title":"First","workspace":1,"order":10,"geometry":{"x":10,"y":1,"width":200,"height":100}},
        \\ {"app_id":"editor","backend":"xwayland","title":"First","instance":"one","workspace":1,"order":11,"geometry":{"x":11,"y":1,"width":200,"height":100}},
        \\ {"app_id":"editor","backend":"xdg","title":"Second","workspace":2,"order":12,"geometry":{"x":12,"y":1,"width":200,"height":100}},
        \\ {"app_id":"editor","backend":"xwayland","title":"First","instance":"two","workspace":2,"order":13,"geometry":{"x":13,"y":1,"width":200,"height":100}},
        \\ {"app_id":"editor","backend":"xdg","title":"Third","workspace":2,"order":14,"geometry":{"x":14,"y":1,"width":200,"height":100}}
        \\]}
    ;
    var saved = try parse(a, bytes);
    defer saved.deinit();
    const windows = saved.value.windows;
    var matches: [5]?u64 = @splat(null);
    const second = WindowIdentity{ .app_id = "editor", .backend = "xdg", .title = "Second", .instance = "" };
    try std.testing.expectEqual(Claim{ .claimed = 2 }, claimWindow(windows, &matches, 101, second));
    try std.testing.expectEqual(@as(u8, 2), windows[2].workspace);
    try std.testing.expectEqual(Claim.already_claimed, claimWindow(windows, &matches, 101, .{ .app_id = "editor", .backend = "xdg", .title = "First", .instance = "" }));
    try std.testing.expectEqual(Claim.unmatched, claimWindow(windows, &matches, 102, .{ .app_id = "editor", .backend = "unknown", .title = "First", .instance = "" }));
    try std.testing.expectEqual(Claim.unmatched, claimWindow(windows, &matches, 102, .{ .app_id = "other", .backend = "xdg", .title = "First", .instance = "" }));
    try std.testing.expectEqual(Claim{ .claimed = 3 }, claimWindow(windows, &matches, 102, .{ .app_id = "editor", .backend = "xwayland", .title = "First", .instance = "two" }));
    try std.testing.expectEqual(Claim{ .claimed = 0 }, claimWindow(windows, &matches, 103, .{ .app_id = "editor", .backend = "xdg", .title = "Renamed", .instance = "" }));
    // The exact saved title was already consumed: advance to the next
    // unclaimed occurrence without letting another client steal that row.
    try std.testing.expectEqual(Claim{ .claimed = 4 }, claimWindow(windows, &matches, 104, second));
    try std.testing.expectEqual(Claim.unmatched, claimWindow(windows, &matches, 105, second));
    try std.testing.expectEqual(Claim{ .claimed = 1 }, claimWindow(windows, &matches, 105, .{ .app_id = "editor", .backend = "xwayland", .title = "First", .instance = "renamed" }));
    try std.testing.expectEqualSlices(?u64, &.{ 103, 105, 101, 102, 104 }, &matches);
}
test "saved window claim preserves occurrence order when titles and instances duplicate" {
    const g: Geometry = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    // Input sequence is authoritative, not order ID, ordinal or position.
    const windows = [_]Window{
        .{ .app_id = "app", .title = "same", .ordinal = 2, .workspace = 1, .order = 20, .geometry = g },
        .{ .app_id = "app", .title = "same", .ordinal = 0, .workspace = 1, .order = 10, .geometry = g },
    };
    var matches: [2]?u64 = @splat(null);
    const identity: WindowIdentity = .{ .app_id = "app", .backend = "xdg", .title = "same", .instance = "" };
    try std.testing.expectEqual(Claim{ .claimed = 0 }, claimWindow(&windows, &matches, 50, identity));
    try std.testing.expectEqual(Claim{ .claimed = 1 }, claimWindow(&windows, &matches, 51, identity));
    try std.testing.expectEqual(Claim.unmatched, claimWindow(&windows, &matches, 52, identity));
    try std.testing.expectEqualSlices(?u64, &.{ 50, 51 }, &matches);
}
