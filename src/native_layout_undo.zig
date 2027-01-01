//! Super+Z in Clint: one step back, as in Classic and with its engine
//! (`undo.zig`, `desktop_model/layout_undo.zig`).
//!
//! On a tiling desktop an entry is a copy of the split trees and windows of
//! the workspaces a change touched. On a stacking desktop it is the window a
//! drag moved or resized. Entries hold no surface pointers: a window that has
//! closed is left out, one that has mapped since keeps its place in the
//! reflow, and a display that is gone keeps the tree it has now.
const std = @import("std");
const c = @import("native_scene");
const undo = @import("undo.zig");
const model = @import("desktop_model").layout_undo;
const layouts = @import("native_auto_layout.zig");
const windows = @import("native_seat_windows.zig");
const workspace = @import("native_workspace.zig");
const snap = @import("snap_model.zig");
const wl = @import("native_resource.zig");
const now = @import("platform").clock.monotonicMs;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Snapshot = undo.LayoutSnapshot;
const alloc = std.heap.c_allocator;

fn existing(server: *Server) ?*undo.Undo {
    return @ptrCast(@alignCast(server.layout_undo orelse return null));
}

fn state(server: *Server) ?*undo.Undo {
    if (existing(server)) |found| return found;
    const new = alloc.create(undo.Undo) catch return null;
    new.* = .{};
    server.layout_undo = new;
    return new;
}

/// The desktop mode changed or the session locked: nothing older applies.
pub fn clear(server: *Server) void {
    if (existing(server)) |found| found.clear();
}

pub fn finish(server: *Server) void {
    const found = existing(server) orelse return;
    found.clear();
    alloc.destroy(found);
    server.layout_undo = null;
}

const Live = struct {
    server: *Server,

    pub const Window = *Surface;

    pub fn byId(live: Live, id: u64) ?*Surface {
        return windows.ipcWindow(live.server, id) catch null;
    }
    // Clint maps no placeholders that a window could replace.
    pub fn byOrder(_: Live, _: u64) ?*Surface {
        return null;
    }
    pub fn front(live: Live, surface: *Surface) *Surface {
        if (!surface.tab_hidden) return surface;
        return @constCast(live.server.tab_host.*.front.?(surface));
    }
};

fn find(server: *Server, saved: Snapshot.Window) ?*Surface {
    return model.target(.{ .id = saved.id, .order = saved.order, .group_hidden = saved.group_hidden }, Live{ .server = server });
}

fn layoutOf(surface: *const Surface) snap.Layout {
    if (surface.maximized) return .maximized;
    if (surface.tile != 0) return .{ .tiled = @fromBackingInt(@intCast(surface.tile - 1)) };
    return if (surface.automatic_box.width != 0) .automatic else .floating;
}

fn stateOf(surface: *const Surface) model.State {
    return .{ .minimized = surface.minimized, .fullscreen = surface.fullscreen, .maximized = surface.maximized };
}

fn membership(surface: *const Surface) model.Membership {
    return .{
        .workspace = @intCast(workspace.slot(surface)),
        .floating = surface.automatic_floating,
        .floating_override = if (surface.automatic_override) surface.automatic_floating else null,
    };
}

fn geometry(box: c.struct_rediwm_snap) undo.Geometry {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn boxOf(from: undo.Geometry) c.struct_rediwm_snap {
    return .{ .x = from.x, .y = from.y, .width = from.width, .height = from.height };
}

/// Dialogs follow their owner, so only owners are recorded.
fn recorded(surface: *Surface) bool {
    return windows.presentAny(surface) and surface.owner == null and surface.tree != null and !surface.x_unmanaged;
}

const Layout = @import("config").workspace_layout.Layout;

pub fn choice(server: *Server, id: u32) ?Layout {
    return switch (layouts.choiceOf(server, id) orelse return null) {
        .floating => .floating,
        .split => .split,
        .scrolling => .scrolling,
    };
}

pub fn choose(server: *Server, id: u32, layout: ?Layout) void {
    layouts.choose(server, id, if (layout) |wanted| switch (wanted) {
        .floating => .floating,
        .split => .split,
        .scrolling => .scrolling,
    } else null);
}

fn capture(server: *Server, ids: []const u32) !*Snapshot {
    c.desktop_layout_sync(server);
    const snapshot = try alloc.create(Snapshot);
    snapshot.* = .{ .allocator = alloc, .generation = 0 };
    errdefer snapshot.destroy();
    if (server.seat != null) if (server.seat.*.selected) |selected| {
        snapshot.focus = selected.*.map_id;
    };
    for (ids, 0..) |id, index| {
        if (id == 0 or id > workspace.count or std.mem.indexOfScalar(u32, ids[0..index], id) != null) continue;
        for (server.heads[0..server.head_count]) |*head| {
            var tree = try layouts.copyTree(server, id, head.mode.identity, alloc);
            errdefer tree.deinit(alloc);
            var strip: @import("scroll_layout.zig").Strip = if (layouts.stripOf(server, id, head.mode.identity)) |live| try live.clone(alloc) else .{};
            errdefer strip.deinit(alloc);
            try snapshot.workspaces.append(alloc, .{ .id = @intCast(id), .output = head.mode.identity, .layout = choice(server, id), .tree = tree, .strip = strip });
        }
    }
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!recorded(surface) or std.mem.indexOfScalar(u32, ids, workspace.slot(surface)) == null) continue;
        const member = membership(surface);
        const again = layouts.remembered(surface);
        try snapshot.windows.append(alloc, .{
            .id = surface.map_id,
            .order = surface.map_id,
            .key = layouts.keyOf(surface),
            .workspace = member.workspace,
            .output = if (surface.tile != 0 or surface.maximized) surface.manual_snap_output else surface.automatic_output,
            .floating = member.floating,
            .floating_override = member.floating_override,
            .maximize_restore = null,
            .geometry = geometry(c.window_bounds(surface)),
            .layout = layoutOf(surface),
            .auto_restore = if (surface.restore.width != 0) geometry(surface.restore) else null,
            .tile_restore = null,
            .reinsert = null,
            .strip_slot = if (again) |from| from.tile else null,
            .strip_column_return = if (again) |from| if (from.column) |column| .{ .workspace = member.workspace, .placement = column } else null else null,
            .group_hidden = surface.tab_hidden,
        });
    }
    return snapshot;
}

/// Null without a tiling desktop, or inside another change.
fn begin(server: *Server, ids: []const u32) ?*Snapshot {
    if (!server.automatic_layout or server.locker != null) return null;
    const engine = state(server) orelse return null;
    if (engine.applying or engine.pending != null) return null;
    return capture(server, ids) catch |err| {
        // A change without a snapshot must not leave an older one to undo.
        engine.clear();
        std.log.scoped(.layout).warn("undo snapshot: {t}", .{err});
        return null;
    };
}

fn changed(server: *Server, snapshot: *Snapshot) bool {
    for (snapshot.workspaces.items) |*saved| {
        if (choice(server, saved.id) != saved.layout) return true;
        const tree = layouts.treeOf(server, saved.id, saved.output);
        if (if (tree) |live| !saved.tree.eql(live) else saved.tree.root != null) return true;
        const strip = layouts.stripOf(server, saved.id, saved.output);
        if (if (strip) |live| !saved.strip.eql(live) else !saved.strip.isEmpty()) return true;
    }
    for (snapshot.windows.items) |saved| {
        const surface = find(server, saved) orelse continue;
        const before: model.Membership = .{ .workspace = saved.workspace, .floating = saved.floating, .floating_override = saved.floating_override };
        if (model.moved(before, saved.layout, membership(surface), layoutOf(surface))) return true;
        if (model.ownsGeometry(saved.layout, stateOf(surface)) and !std.meta.eql(geometry(c.window_bounds(surface)), saved.geometry)) return true;
    }
    return false;
}

pub const Size = struct { id: u64, width: i32, height: i32 };

/// Takes ownership. A change that changed nothing leaves the older entry.
fn record(server: *Server, snapshot: *Snapshot, resized: ?Size) void {
    // The client commits a new size later, so compare the one asked for.
    const resize = if (resized) |size| for (snapshot.windows.items) |window| {
        if (window.id == size.id) break window.geometry.width != size.width or window.geometry.height != size.height;
    } else false else false;
    const engine = existing(server) orelse return snapshot.destroy();
    if (!server.automatic_layout or (!resize and !changed(server, snapshot))) return snapshot.destroy();
    engine.record(.{ .kind = .workspace_layout, .press_seq = engine.press_seq, .at_ms = 0, .focus = snapshot.focus, .snapshot = snapshot }, now());
}

/// One change to the layout of the workspaces `ids`, with whatever it does in
/// turn. Outside a tiling desktop it records nothing, as in Classic.
pub const Transaction = struct {
    server: *Server,
    snapshot: ?*Snapshot,
    resized: ?Size = null,

    pub fn start(server: *Server, ids: []const u32) Transaction {
        const snapshot = begin(server, ids);
        if (snapshot != null) existing(server).?.applying = true;
        return .{ .server = server, .snapshot = snapshot };
    }

    pub fn end(self: *Transaction) void {
        const snapshot = self.snapshot orelse return;
        self.snapshot = null;
        existing(self.server).?.applying = false;
        record(self.server, snapshot, self.resized);
    }
};

/// One window control's change of layout, as Classic's `setLayout`: a layout
/// entry on a tiling desktop, the window's own on a stacking one.
pub const Control = struct {
    layout: Transaction,
    surface: *Surface,
    before: ?undo.WindowState,

    pub fn start(surface: *Surface) Control {
        const server: *Server = surface.server;
        var before: ?undo.WindowState = null;
        if (!server.automatic_layout and server.locker == null) {
            before = windowState(surface, c.window_bounds(surface));
            if (surface.restore.width != 0) before.?.maximize_restore = geometry(surface.restore);
        }
        return .{ .layout = .start(server, &.{workspace.slot(surface)}), .surface = surface, .before = before };
    }

    pub fn end(self: *Control) void {
        self.layout.end();
        const before = self.before orelse return;
        self.before = null;
        if (before.layout.eql(layoutOf(self.surface))) return;
        const engine = state(self.surface.server) orelse return;
        engine.record(.{ .kind = .resize, .press_seq = engine.press_seq, .at_ms = 0, .window = before }, now());
    }
};

fn windowState(surface: *Surface, box: c.struct_rediwm_snap) undo.WindowState {
    return .{ .id = surface.map_id, .x = box.x, .y = box.y, .width = box.width, .height = box.height, .zoom_index = 0, .layout = layoutOf(surface) };
}

/// A pointer took hold of `surface`. `pair` is a divider between two snapped
/// halves, whose sizes no entry can hold.
pub fn gestureBegin(server: *Server, surface: *Surface, resizing: bool, pair: bool) void {
    const engine = state(server) orelse return;
    engine.drop();
    engine.nextPress();
    if (pair) return engine.clear();
    if (server.automatic_layout) {
        const snapshot = begin(server, &.{workspace.slot(surface)}) orelse return;
        return engine.begin(.{ .kind = .workspace_layout, .press_seq = engine.press_seq, .at_ms = 0, .focus = snapshot.focus, .snapshot = snapshot });
    }
    var before = windowState(surface, c.window_bounds(surface));
    if (surface.restore.width != 0) before.maximize_restore = geometry(surface.restore);
    engine.begin(.{ .kind = if (resizing) .resize else .move, .press_seq = engine.press_seq, .at_ms = 0, .window = before });
}

pub fn joined(server: *Server, peer: *Surface) void {
    const engine = existing(server) orelse return;
    const change = &(engine.pending orelse return);
    if (change.kind == .resize) change.docked_peer = peer.map_id;
}

/// The window may be gone. `box` is the size a resize asked for last.
pub fn gestureEnd(server: *Server, target: ?*Surface, cancel: bool, box: ?c.struct_rediwm_snap) void {
    const engine = existing(server) orelse return;
    const pending = engine.pending orelse return;
    const surface = target orelse return engine.drop();
    if (cancel) return engine.drop();
    if (pending.snapshot) |snapshot| {
        engine.pending = null;
        return record(server, snapshot, if (box) |size| .{ .id = surface.map_id, .width = size.width, .height = size.height } else null);
    }
    engine.commit(now(), .{ .window = windowState(surface, box orelse c.window_bounds(surface)) });
}

/// Undoes the last change and says what kind it was. The caller has checked
/// that nothing else has hold of the windows.
pub fn run(server: *Server) ?undo.Kind {
    const engine = existing(server) orelse return null;
    const change = engine.slot orelse return null;
    engine.slot = null;
    defer change.deinit();
    engine.applying = true;
    defer engine.applying = false;
    if (change.snapshot) |snapshot| return if (apply(server, snapshot)) change.kind else null;
    const saved = change.window orelse return null;
    const surface = windows.ipcWindow(server, saved.id) catch return null;
    if (surface.tab_hidden or surface.minimized or surface.fullscreen) return null;
    const native = @import("native_window.zig");
    if (change.docked_peer) |id| {
        const peer = windows.ipcWindow(server, id) catch return null;
        if (peer.tile == 0 or peer.restore.width == 0 or peer.fullscreen or peer.minimized) return null;
        native.restoreFloating(peer, peer.restore);
    }
    if (saved.layout == .maximized) {
        native.restoreMode(surface, true, false);
        repaint(server);
        return change.kind;
    }
    if (surface.maximized) native.restoreMode(surface, false, false);
    place(surface, .{ .x = saved.x, .y = saved.y, .width = saved.width, .height = saved.height }, saved.layout, saved.maximize_restore, 0);
    repaint(server);
    return change.kind;
}

/// Puts a window that is neither minimized nor covered into `layout`.
fn place(surface: *Surface, box: undo.Geometry, layout: snap.Layout, restore: ?undo.Geometry, output: u64) void {
    const limits = surface.window.limits;
    const size = model.restoredSize(box.width, box.height, .{ .min_width = limits.min_width, .min_height = limits.min_height, .max_width = limits.max_width, .max_height = limits.max_height });
    var wanted = boxOf(box);
    wanted.width = size.width;
    wanted.height = size.height;
    const native = @import("native_window.zig");
    switch (layout) {
        .floating => native.restoreFloating(surface, wanted),
        .tiled => |tile| native.restoreTile(surface, tile, if (restore) |saved| boxOf(saved) else .{}, output),
        // The next scene pass gives it its tile.
        .automatic => native.restoreAutomatic(surface, if (restore) |saved| boxOf(saved) else .{}),
        .maximized => {},
    }
}

fn apply(server: *Server, snapshot: *Snapshot) bool {
    if (!server.automatic_layout) return false;
    for (snapshot.workspaces.items) |*saved| {
        choose(server, saved.id, saved.layout);
        for (snapshot.windows.items) |window| if (window.workspace == saved.id) if (find(server, window)) |surface| {
            saved.tree.rename(window.key, layouts.keyOf(surface));
            saved.strip.rename(window.key, layouts.keyOf(surface));
        };
        layouts.replaceTree(server, saved.id, saved.output, &saved.tree);
        layouts.replaceStrip(server, saved.id, saved.output, &saved.strip, null);
    }
    for (snapshot.windows.items) |saved| {
        const surface = find(server, saved) orelse continue;
        surface.workspace_id = saved.workspace;
        if (model.restores(saved.layout, stateOf(surface))) {
            const same = saved.layout == .floating and layoutOf(surface) == .floating and std.meta.eql(geometry(c.window_bounds(surface)), saved.geometry);
            if (!same) place(surface, saved.geometry, saved.layout, saved.auto_restore, saved.output);
            if (saved.layout == .automatic) {
                surface.automatic_output = @intCast(saved.output);
                layouts.rememberReturn(surface, saved.strip_slot, if (saved.strip_column_return) |column| column.placement else null);
            }
        }
        surface.automatic_floating = saved.floating;
        surface.automatic_override = saved.floating_override != null;
    }
    repaint(server);
    if (snapshot.focus) |id| if (server.seat) |seat| {
        const surface = windows.ipcWindow(server, id) catch return true;
        if (!surface.minimized) _ = c.seat_focus_window_id(seat, id);
    };
    return true;
}

fn repaint(server: *Server) void {
    c.window_refresh(server);
    server.full_repaint = true;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    c.desktop_windows_changed(server);
    @import("native_state_note.zig").changed(server);
}
