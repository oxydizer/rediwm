//! Client side of rediwm_client_inspection_v1 and the wire types both sides
//! share. An app binds the manager from the registry handler, attaches one
//! inspection object per surface before the shell role, and answers
//! `snapshot_request` with a JSON snapshot of its actionable regions: call
//! `bind` from the registry handler, `attach` once the wl_surface exists,
//! `answer` on a request, and `deinit` on shutdown. Mirrors `client_tabs.zig`.
//!
//! The compositor parses the payload into the same types
//! (`ClientInspection.zig`), so the schema is defined once, here. Bounds are
//! part of the contract: `max_payload` bytes for the whole snapshot, `max_name`
//! bytes per name or path (cut on a character boundary), at most `max_entries`
//! entries per reply. Inspection is read-only: building a snapshot must never
//! change application state.
const std = @import("std");
const wl = @import("wayland").client.wl;
const rediwm = @import("wayland").client.rediwm;
const Self = @This();

/// Whole-snapshot payload bound (the protocol error above this).
pub const max_payload = 64 * 1024;
/// One chunk's bound: every Wayland message stays well under libwayland's
/// 4096-byte cap.
pub const max_chunk = 3072;
/// Longest name or path kept, in bytes, cut on a character boundary.
pub const max_name = 256;
/// Most entries one snapshot enumerates.
pub const max_entries = 256;

/// A rectangle in the client's local logical pixels.
pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };

/// One actionable control: toolbar button, chevron, status segment, terminal
/// control. `id` is the stable semantic name (for example "back", "up",
/// "details_chevron"); never a label.
pub const Control = struct {
    id: []const u8,
    rect: Rect,
    enabled: bool = true,
};

/// One location-bar breadcrumb. `index` counts from the root; `path` is the
/// folder clicking it navigates to.
pub const Crumb = struct { index: u32, path: []const u8, rect: Rect };

/// One sidebar row. `kind` says what `id` means: a builtin's place name
/// ("Home", "Trash"), a pin's path, a device's name, a branch's name; a
/// section header names its section.
pub const RowKind = enum {
    builtin,
    pin,
    device,
    eject,
    git_repository,
    git_branch,
    git_reason,
    section_header,
    bookmark_lock,
};
pub const SidebarRow = struct {
    kind: RowKind,
    id: []const u8,
    rect: Rect,
    enabled: bool = true,
    visible: bool = true,
};

/// One file entry, identified by name and path — never by index alone.
/// `visible` says whether the viewport currently shows its rect: an
/// explicit range may describe rows off screen.
pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    rect: Rect,
    is_dir: bool = false,
    selected: bool = false,
    enabled: bool = true,
    visible: bool = true,
};

/// One row of the open menu. `id` is the action ("open", "rename",
/// "empty_trash", a sort option's name); never the label.
pub const MenuRow = struct { id: []const u8, rect: Rect, enabled: bool = true };

/// One footer button of the open dialog, identified by its action.
pub const DialogButton = struct { id: []const u8, rect: Rect, enabled: bool = true };

/// One player-section control ("play", "stop", "slider", "playlist",
/// "previous", "next", "repeat", "expand").
pub const PlayerControl = struct { id: []const u8, rect: Rect, enabled: bool = true };

/// One playlist queue row, identified by the player's track id.
pub const PlaylistRow = struct { id: []const u8, path: []const u8, rect: Rect, selected: bool = false };

/// The play/pause button on an audio file's row, identified like the entry
/// it belongs to (name and path — never an index). Only rows the entry
/// window already describes appear, so the payload stays bounded.
pub const AudioButton = struct { name: []const u8, path: []const u8, rect: Rect, visible: bool = true };

/// One chooser control: "filename", "accept", "cancel", "filter" or a choice
/// row's value.
pub const ChooserControl = struct { id: []const u8, rect: Rect, enabled: bool = true };

/// What an open menu is and its rows.
pub const MenuState = struct { kind: []const u8, rows: []const MenuRow };

/// What an open dialog is and its footer buttons.
pub const DialogState = struct { kind: []const u8, buttons: []const DialogButton };

/// The chooser's controls while it is open.
pub const ChooserState = struct { controls: []const ChooserControl };

/// The window's whole actionable surface. Rects are client-local; the caller
/// resolves them against the window's placement at interaction time.
pub const Snapshot = struct {
    width: i32,
    height: i32,
    scale: i32,
    folder: []const u8,
    list_view: bool,
    location_field: Rect,
    toolbar: []const Control,
    breadcrumbs: []const Crumb,
    sidebar_rows: []const SidebarRow,
    viewport: Rect,
    entries: []const Entry,
    /// The first entry `entries` covers, and the folder's whole entry count:
    /// a large folder is a windowed view, never an unbounded enumeration.
    entries_offset: u32,
    entries_total: u32,
    audio_buttons: []const AudioButton = &.{},
    player_section: ?Rect = null,
    player_controls: []const PlayerControl = &.{},
    playlist: []const PlaylistRow = &.{},
    playlist_close: ?Rect = null,
    status_segments: []const Control = &.{},
    terminal_controls: []const Control = &.{},
    menu: ?MenuState = null,
    dialog: ?DialogState = null,
    chooser: ?ChooserState = null,

    /// App-kit clients describe their controls in content coordinates.
    /// Account for the host's optional titlebar exactly once.
    pub fn window(app: anytype, titlebar: i32) Snapshot {
        const empty = std.mem.zeroes(Rect);
        return .{
            .width = app.w,
            .height = app.h + titlebar,
            .scale = app.scale,
            .folder = "",
            .list_view = false,
            .location_field = empty,
            .toolbar = &.{},
            .breadcrumbs = &.{},
            .sidebar_rows = &.{},
            .viewport = empty,
            .entries = &.{},
            .entries_offset = 0,
            .entries_total = 0,
        };
    }

    /// A flat form of named buttons and fields. Borrow names from the live
    /// tree, clip to the visible window and never publish field contents.
    pub fn widgets(app: anytype, allocator: std.mem.Allocator, titlebar: i32, nodes: []const @import("layout.zig").Widget) !Snapshot {
        var result = window(app, titlebar);
        if (app.suspended or app.closed) return result;
        var controls: std.ArrayList(Control) = .empty;
        const width: f32 = @floatFromInt(app.w);
        const height: f32 = @floatFromInt(app.h);
        for (nodes) |*node| {
            const x = @max(0, node.computed_x);
            const y = @max(0, node.computed_y);
            const w = @min(width, node.computed_x + node.computed_width) - x;
            const h = @min(height, node.computed_y + node.computed_height) - y;
            if (w <= 0 or h <= 0) continue;
            try controls.append(allocator, .{
                .id = node.name orelse continue,
                .enabled = @import("input.zig").isTabFocusable(node),
                .rect = .{ .x = x, .y = y + @as(f32, @floatFromInt(titlebar)), .w = w, .h = h },
            });
        }
        result.toolbar = controls.items;
        return result;
    }
};

manager: ?*rediwm.ClientInspectionV1 = null,
surface_obj: ?*rediwm.ClientInspectionSurfaceV1 = null,
/// Asks the app for a snapshot: build one from the current layout and call
/// `answer` with it. The request is only a description request.
handler: ?*const fn (ctx: *anyopaque, serial: u32, entry_offset: u32, entry_count: u32) void = null,
handler_ctx: ?*anyopaque = null,

pub fn bind(self: *Self, registry: *wl.Registry, name: u32, interface: []const u8, version: u32) void {
    if (std.mem.eql(u8, interface, "rediwm_client_inspection_v1") and self.manager == null) {
        self.manager = registry.bind(name, rediwm.ClientInspectionV1, @min(version, 1)) catch null;
    }
}

/// Whether the compositor offers inspection.
pub fn available(self: *const Self) bool {
    return self.manager != null;
}

/// Creates the inspection object for `surface`; call once, before the shell
/// role. `ctx` must outlive it.
pub fn attach(self: *Self, surface: *wl.Surface, ctx: *anyopaque, handler: *const fn (ctx: *anyopaque, serial: u32, entry_offset: u32, entry_count: u32) void) void {
    const manager = self.manager orelse return;
    if (self.surface_obj != null) return;
    const obj = manager.getInspection(surface) catch return;
    obj.setListener(*Self, event, self);
    self.surface_obj = obj;
    self.handler = handler;
    self.handler_ctx = ctx;
}

/// Answers `serial` with `snapshot` as bounded JSON, in chunks no Wayland
/// message could refuse (libwayland caps a message at 4096 bytes). Builds
/// nothing itself: the app's handler already derived the snapshot from its
/// own geometry. Returns false when the payload cannot fit the bound.
pub fn answer(self: *Self, serial: u32, snapshot: *const Snapshot, allocator: std.mem.Allocator) bool {
    const obj = self.surface_obj orelse return false;
    var buf: []u8 = undefined;
    const payload = serialize(allocator, snapshot, &buf) catch return false;
    defer allocator.free(buf);
    if (payload.len > max_payload) return false;
    var rest = payload;
    while (rest.len > 0) {
        const take = @min(rest.len, max_chunk);
        // The wire string arg is NUL-terminated; the terminator rides along.
        const sent = allocator.allocSentinel(u8, take, 0) catch return false;
        defer allocator.free(sent);
        @memcpy(sent[0..take], rest[0..take]);
        obj.snapshotPart(serial, sent);
        rest = rest[take..];
    }
    obj.snapshot(serial);
    return true;
}

pub fn deinit(self: *Self) void {
    if (self.surface_obj) |obj| obj.destroy();
    if (self.manager) |manager| manager.destroy();
    self.* = .{};
}

fn event(_: *rediwm.ClientInspectionSurfaceV1, ev: rediwm.ClientInspectionSurfaceV1.Event, self: *Self) void {
    switch (ev) {
        .snapshot_request => |req| if (self.handler) |handler| handler(self.handler_ctx.?, req.serial, req.entry_offset, req.entry_count),
    }
}

/// `text` cut to `max_name` bytes on a character boundary, stopping at an
/// interior NUL the wire cannot carry.
pub fn cutName(buf: *[max_name + 1]u8, text: []const u8) []const u8 {
    var end = @min(text.len, max_name);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    @memcpy(buf[0..end], text[0..end]);
    const len = std.mem.indexOfScalar(u8, buf[0..end], 0) orelse end;
    return buf[0..len];
}

/// Serializes `snapshot` into `buf`, which the caller owns and frees. The
/// output is exactly what the compositor parses back into `Snapshot`.
pub fn serialize(allocator: std.mem.Allocator, snapshot: *const Snapshot, buf: *[]u8) ![]const u8 {
    buf.* = try std.json.Stringify.valueAlloc(allocator, snapshot.*, .{});
    return buf.*;
}

/// Parses a payload back into a `Snapshot`; the compositor side of the
/// contract, and the test round-trip. Invalid JSON, an over-long payload or
/// an unknown field fails: client and compositor share this schema.
pub fn parse(allocator: std.mem.Allocator, payload: []const u8) !Snapshot {
    if (payload.len > max_payload) return error.PayloadTooLarge;
    return try std.json.parseFromSliceLeaky(Snapshot, allocator, payload, .{});
}

test "a snapshot serializes and parses back identically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = Snapshot{
        .width = 960,
        .height = 540,
        .scale = 1,
        .folder = "/tmp/semantic \"test\"",
        .list_view = false,
        .location_field = .{ .x = 120, .y = 6, .w = 600, .h = 30 },
        .toolbar = &.{.{ .id = "back", .rect = .{ .x = 12, .y = 7, .w = 28, .h = 28 }, .enabled = false }},
        .breadcrumbs = &.{.{ .index = 0, .path = "/home", .rect = .{ .x = 130, .y = 6, .w = 50, .h = 30 } }},
        .sidebar_rows = &.{.{ .kind = .builtin, .id = "Home", .rect = .{ .x = 10, .y = 60, .w = 180, .h = 32 } }},
        .viewport = .{ .x = 208, .y = 42, .w = 752, .h = 470 },
        .entries = &.{.{ .name = "a.txt", .path = "/tmp/a.txt", .rect = .{ .x = 228, .y = 62, .w = 230, .h = 150 }, .is_dir = true, .selected = true }},
        .entries_offset = 0,
        .entries_total = 1,
        .audio_buttons = &.{.{ .name = "song.wav", .path = "/tmp/song.wav", .rect = .{ .x = 240, .y = 70, .w = 28, .h = 28 } }},
        .player_section = .{ .x = 0, .y = 450, .w = 208, .h = 90 },
        .player_controls = &.{.{ .id = "play", .rect = .{ .x = 80, .y = 520, .w = 28, .h = 28 } }},
        .playlist = &.{.{ .id = "/tmp/song.wav", .path = "/tmp/song.wav", .rect = .{ .x = 8, .y = 80, .w = 150, .h = 32 } }},
        .playlist_close = .{ .x = 150, .y = 58, .w = 24, .h = 24 },
        .status_segments = &.{.{ .id = "media", .rect = .{ .x = 2, .y = 515, .w = 22, .h = 20 } }},
        .menu = .{ .kind = "file", .rows = &.{.{ .id = "rename", .rect = .{ .x = 300, .y = 60, .w = 200, .h = 30 } }} },
    };
    var buf: []u8 = undefined;
    const payload = try serialize(a, &snapshot, &buf);
    const back = try parse(a, payload);
    try std.testing.expectEqual(snapshot.width, back.width);
    try std.testing.expectEqualStrings(snapshot.folder, back.folder);
    try std.testing.expectEqual(snapshot.toolbar.len, back.toolbar.len);
    try std.testing.expectEqualStrings(snapshot.toolbar[0].id, back.toolbar[0].id);
    try std.testing.expect(!back.toolbar[0].enabled);
    try std.testing.expectEqual(snapshot.entries[0].rect.h, back.entries[0].rect.h);
    try std.testing.expect(back.entries[0].selected);
    try std.testing.expectEqual(snapshot.audio_buttons.len, back.audio_buttons.len);
    try std.testing.expectEqualStrings(snapshot.audio_buttons[0].name, back.audio_buttons[0].name);
    try std.testing.expectEqualStrings(snapshot.audio_buttons[0].path, back.audio_buttons[0].path);
    try std.testing.expectEqual(snapshot.audio_buttons[0].rect.w, back.audio_buttons[0].rect.w);
    try std.testing.expect(back.audio_buttons[0].visible);
    try std.testing.expectEqual(SidebarRow, @TypeOf(back.sidebar_rows[0]));
    try std.testing.expectEqualStrings(back.menu.?.rows[0].id, "rename");
    try std.testing.expect(payload.len <= max_payload);
}

test "names are cut on a character boundary and at an interior NUL" {
    var buf: [max_name + 1]u8 = undefined;
    try std.testing.expectEqualStrings("héllo", cutName(&buf, "héllo"));
    var long: [max_name + 2]u8 = undefined;
    @memset(&long, 'a');
    long[max_name - 1] = 0xC3;
    long[max_name] = 0xA9;
    try std.testing.expectEqual(@as(usize, max_name - 1), cutName(&buf, &long).len);
    try std.testing.expectEqualStrings("ab", cutName(&buf, "ab\x00cd"));
}

test "an unknown field is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnknownField, parse(a, "{\"width\":960,\"mystery\":1}"));
    // Required fields may not be missing either.
    try std.testing.expectError(error.MissingField, parse(a, "{\"width\":960}"));
}
