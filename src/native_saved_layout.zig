//! `save_layout` and `restore_layout` in Clint, in Classic's files and format.
//!
//! The layout is read and applied on the event loop; only bytes and a path go
//! to the disk worker. Titles are left empty, as in Classic: they can name
//! documents and web pages. Tab groups are not saved, as in Classic, so a group
//! is its front window here. The format has one split tree and one strip for a
//! workspace: with several displays they are those of the first one with tiles,
//! and windows elsewhere keep their display.
const std = @import("std");
const c = @import("native_scene");
const format = @import("config").workspace_layout;
const model = @import("desktop_model").saved_layout;
const auto = @import("auto_layout.zig");
const scroll = @import("scroll_layout.zig");
const undo = @import("native_layout_undo.zig");
const snap = @import("snap_model.zig");
const layouts = @import("native_auto_layout.zig");
const native = @import("native_window.zig");
const windows = @import("native_seat_windows.zig");
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const Host = @import("native_desktop.zig").Host;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
const alloc = std.heap.c_allocator;
const log = std.log.scoped(.config);

pub const Op = enum { save, restore };

/// One request. A save without bytes yet waits behind an earlier restore, and
/// reads the layout once that one is applied.
const Task = struct {
    pub const finish_on_shutdown = true;
    op: Op,
    name: []const u8,
    path: []const u8,
    bytes: ?[]const u8,
    failure: ?anyerror = null,

    pub fn run(self: *Task, io: std.Io) void {
        self.work(io) catch |err| {
            self.failure = err;
        };
    }

    fn work(self: *Task, io: std.Io) !void {
        switch (self.op) {
            // Nothing open leaves the earlier file alone, as in Classic.
            .save => if (self.bytes) |bytes| if (bytes.len != 0) try @import("config_runtime/layout_file.zig").write(io, self.path, bytes, null),
            .restore => self.bytes = try std.Io.Dir.cwd().readFileAlloc(io, self.path, alloc, .limited(1 << 20)),
        }
    }

    pub fn complete(self: *Task, host: *Host) void {
        self.finish(host) catch |err| log.warn("{t}_layout '{s}': {t}", .{ self.op, self.name, err });
    }

    fn finish(self: *Task, host: *Host) !void {
        if (self.op == .restore) host.layout_restores -= 1;
        if (self.failure) |err| return err;
        const server: *Server = @ptrCast(@alignCast(host.server));
        switch (self.op) {
            .save => if (self.bytes == null) try request(host, .save, self.name),
            .restore => try apply(server, self.bytes.?),
        }
    }

    pub fn deinit(self: *Task) void {
        alloc.free(self.name);
        alloc.free(self.path);
        if (self.bytes) |bytes| alloc.free(bytes);
    }
};

/// Queues a save or restore of the layout called `name`.
pub fn request(host: *Host, op: Op, name: []const u8) !void {
    if (name.len == 0 or name.len > 200 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidLayoutName;
    const server: *Server = @ptrCast(@alignCast(host.server));
    if (server.locker != null) return error.SessionLocked;
    const config_path = try @import("config").path.resolvePath(host.env, alloc);
    defer alloc.free(config_path);
    var task: Task = .{ .op = op, .name = try alloc.dupe(u8, name), .path = "", .bytes = null };
    errdefer task.deinit();
    task.path = try std.fmt.allocPrint(alloc, "{s}/layouts/{s}.toml", .{ std.fs.path.dirname(config_path) orelse ".", name });
    if (op == .save and host.layout_restores == 0) task.bytes = try capture(server);
    try host.ensureCaptureDisk();
    try host.capture_disk.?.submit(Task, task);
    if (op == .restore) host.layout_restores += 1;
}

/// Windows with a place of their own, oldest first.
fn next(surfaces: *wl.Surfaces) ?*Surface {
    while (surfaces.next()) |surface| {
        if (windows.presentAny(surface) and surface.owner == null and surface.tree != null and !surface.x_unmanaged and !surface.tab_hidden) return surface;
    }
    return null;
}

fn text(value: [*c]const u8) []const u8 {
    return if (value != null) std.mem.span(value) else "";
}

fn backend(surface: *const Surface) []const u8 {
    return if (surface.xwayland) "xwayland" else "xdg";
}

fn floatingBox(surface: *Surface) Box {
    return if (surface.restore.width > 0 and surface.restore.height > 0) surface.restore else c.window_bounds(surface);
}

fn geometry(box: Box) format.Geometry {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn boxOf(from: format.Geometry) Box {
    return .{ .x = from.x, .y = from.y, .width = from.width, .height = from.height };
}

fn capture(server: *Server) ![]const u8 {
    if (!server.automatic_layout) return flat(server);
    c.desktop_layout_sync(server);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(format.Window) = .empty;
    var used: u32 = server.workspace_existing | workspace.bit(workspace.active(server));
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (next(&surfaces)) |surface| {
        const box = floatingBox(surface);
        if (box.width <= 0 or box.height <= 0) continue;
        const id = workspace.slot(surface);
        used |= workspace.bit(id);
        var ordinal: usize = 0;
        for (rows.items) |row| if (std.mem.eql(u8, row.app_id, text(surface.app_id)) and std.mem.eql(u8, row.backend, backend(surface))) {
            ordinal += 1;
        };
        try rows.append(a, .{
            .app_id = text(surface.app_id),
            .backend = backend(surface),
            .ordinal = ordinal,
            .workspace = @intCast(id),
            .order = layouts.keyOf(surface).id,
            .floating = surface.automatic_floating,
            .floating_override = if (surface.automatic_override) surface.automatic_floating else null,
            .geometry = geometry(box),
            .tile = if (surface.tile != 0) @tagName(@as(snap.Tile, @fromBackingInt(@intCast(surface.tile - 1)))) else null,
            .maximized = surface.maximized,
            .fullscreen = surface.fullscreen,
            .minimized = surface.minimized,
        });
    }
    var slots: std.ArrayList(format.Workspace) = .empty;
    for (1..workspace.count + 1) |index| {
        const id: u32 = @intCast(index);
        if (used & workspace.bit(id) == 0) continue;
        var slot: format.Workspace = .{
            .id = @intCast(id),
            .layout = undo.choice(server, id),
            .visible = id == workspace.active(server),
        };
        for (server.heads[0..server.head_count], 0..) |*head, at| {
            if (at == 0) slot.output = std.mem.sliceTo(&head.mode.name, 0);
            const tree = layouts.treeOf(server, id, head.mode.identity) orelse continue;
            const strip = layouts.stripOf(server, id, head.mode.identity) orelse continue;
            if (tree.root == null and strip.isEmpty()) continue;
            var nodes: std.ArrayList(format.Node) = .empty;
            if (tree.root) |root| try model.flatten(format.Node, a, &nodes, root);
            slot.nodes = nodes.items;
            slot.columns = try model.columnsOf(format.Column, format.ColumnMember, a, strip);
            slot.view = layouts.restingView(server, slot.id, head.mode.identity);
            slot.output = std.mem.sliceTo(&head.mode.name, 0);
            break;
        }
        const focus = if (id == workspace.active(server)) (if (server.seat != null and server.seat.*.selected != null) server.seat.*.selected.*.map_id else 0) else server.workspace_focus[id - 1];
        if (windows.ipcWindow(server, focus)) |surface| {
            const owner: *Surface = @constCast(workspace.owner(surface));
            if (!owner.tab_hidden) slot.focus_order = layouts.keyOf(owner).id;
        } else |_| {}
        try slots.append(a, slot);
    }
    return format.stringify(alloc, .{ .mode = if (server.automatic_scrolling) .scrolling else .tiling, .windows = rows.items, .workspaces = slots.items });
}

/// A stacking desktop saves places only, as Classic does without workspaces.
fn flat(server: *Server) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (next(&surfaces)) |surface| {
        const app_id = text(surface.app_id);
        // The older format cannot quote these.
        if (app_id.len == 0 or std.mem.indexOfAny(u8, app_id, "\"\\\r\n") != null) continue;
        const box = floatingBox(surface);
        try out.print(alloc, "[[window]]\napp_id = \"{s}\"\nx = {d}\ny = {d}\nwidth = {d}\nheight = {d}\nzoom_index = 0\n\n", .{ app_id, box.x, box.y, box.width, box.height });
    }
    return out.toOwnedSlice(alloc);
}

fn apply(server: *Server, bytes: []const u8) !void {
    const seat = try windows.freeSeat(server);
    if (server.automatic_layout) return applyWorkspaces(server, seat, bytes);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var saved = try format.Flat.fromBytes(arena.allocator(), bytes);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (next(&surfaces)) |surface| {
        const row = saved.claim(text(surface.app_id)) orelse continue;
        // A window the user has snapped or covered keeps that.
        if (surface.minimized or surface.maximized or surface.fullscreen or surface.tile != 0) continue;
        if (row.geometry) |box| native.restoreFloating(surface, boxOf(box));
        native.ipcMove(server, surface.map_id, row.x, row.y, null) catch |err| log.debug("restore_layout: {t}", .{err});
    }
    undo.clear(server);
}

const Live = struct {
    server: *Server,

    /// The windows as the members they are about to be.
    pub fn member(live: Live, id: u64, _: u8) ?auto.Member {
        const surface = windows.ipcWindow(live.server, id) catch return null;
        const key = layouts.keyOf(surface);
        return .{ .key = key, .order = key.id };
    }
};

fn applyWorkspaces(server: *Server, seat: *c.struct_seat, bytes: []const u8) !void {
    // Places of a stacking desktop say nothing about tiles.
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, bytes, " \t\r\n"), "{")) return error.NoTiledLayout;
    if (server.head_count == 0) return error.OutputUnavailable;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = (try format.parse(a, bytes)).value;
    const matches = try a.alloc(?u64, saved.windows.len);
    @memset(matches, null);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (next(&surfaces)) |surface| {
        _ = format.claimWindow(saved.windows, matches, surface.map_id, .{ .app_id = text(surface.app_id), .backend = backend(surface), .instance = "" });
    }
    // Everything that can fail comes before the first change.
    const trees = try a.alloc(auto.Tree, saved.workspaces.len);
    @memset(trees, .{});
    defer for (trees) |*tree| tree.deinit(alloc);
    const all = try a.alloc(scroll.Strip, saved.workspaces.len);
    @memset(all, .{});
    defer for (all) |*strip| strip.deinit(alloc);
    for (saved.workspaces, trees, all) |slot, *tree, *strip| {
        if (slot.id > workspace.count) continue;
        tree.* = try model.tree(alloc, slot.nodes, saved.windows, matches, Live{ .server = server });
        strip.* = try model.strip(scroll, alloc, slot.columns, slot.view, saved.windows, matches, Live{ .server = server });
    }

    undo.clear(server);
    server.workspace_enabled = true;
    server.workspace_id = workspace.active(server);
    for (saved.windows, matches) |row, match| {
        const surface = windows.ipcWindow(server, match orelse continue) catch continue;
        if (row.workspace > workspace.count) continue;
        surface.workspace_id = row.workspace;
        native.restoreMode(surface, false, false);
        const tile = if (row.tile) |name| std.meta.stringToEnum(snap.Tile, name) else null;
        const box = boxOf(row.auto_restore orelse row.geometry);
        if (tile) |at| {
            native.restoreTile(surface, at, box, 0);
        } else if (row.floating_override orelse row.floating) {
            native.restoreFloating(surface, box);
        } else native.restoreAutomatic(surface, box);
        surface.automatic_floating = row.floating;
        surface.automatic_override = row.floating_override != null;
        native.restoreMode(surface, row.maximized, row.fullscreen);
    }
    var shown: ?u32 = null;
    for (saved.workspaces, trees, all) |slot, *tree, *strip| {
        if (slot.id > workspace.count) continue;
        const bit = workspace.bit(slot.id);
        server.workspace_existing |= bit;
        undo.choose(server, slot.id, slot.layout);
        if (slot.visible) shown = slot.id;
        const head = for (server.heads[0..server.head_count]) |*head| {
            if (std.mem.eql(u8, slot.output, std.mem.sliceTo(&head.mode.name, 0))) break head;
        } else &server.heads[0];
        // A tile on this display belongs to the tree; its window must too.
        for (saved.windows, matches) |row, match| if (row.workspace == slot.id) {
            const surface = windows.ipcWindow(server, match orelse continue) catch continue;
            const placed = for (slot.nodes) |node| {
                if (node.id == row.order) break true;
            } else for (slot.columns) |column| {
                if (for (column.members) |member| {
                    if (member.id == row.order) break true;
                } else false) break true;
            } else false;
            if (placed) surface.automatic_output = head.mode.identity;
        };
        layouts.replaceTree(server, slot.id, head.mode.identity, tree);
        layouts.replaceStrip(server, slot.id, head.mode.identity, strip, slot.view);
        if (slot.focus_order) |order| if (model.claimed(saved.windows, matches, order)) |id| {
            server.workspace_focus[slot.id - 1] = id;
            server.workspace_desktop[slot.id - 1] = false;
        };
    }
    for (saved.windows, matches) |row, match| if (row.minimized) {
        const surface = windows.ipcWindow(server, match orelse continue) catch continue;
        if (row.workspace <= workspace.count) surface.minimized = true;
    };
    c.window_refresh(server);
    const active = workspace.active(server);
    const wanted = shown orelse active;
    if (wanted != active) {
        _ = c.desktop_workspace_select(server, wanted);
    } else if (server.workspace_focus[active - 1] != 0) {
        const id = server.workspace_focus[active - 1];
        if (windows.ipcWindow(server, id)) |surface| {
            if (!surface.minimized and workspace.visible(surface)) _ = c.seat_focus_window_id(seat, id);
        } else |_| {}
    }
    server.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .seat_windows_switch_to);
    c.desktop_windows_changed(server);
    @import("native_state_note.zig").changed(server);
}
