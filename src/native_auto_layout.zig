//! Automatic split placement for the opt-in desktop. Policy is shared with
//! the wlroots compositor; only membership and XDG configure transport differ.
const std = @import("std");
const c = @import("native_scene");
const geometry = @import("native_model_geometry.zig");
const layout = @import("auto_layout.zig");
const membership = @import("tiling_membership.zig");
const Floating = @import("desktop_model").floating;
const tile_drag = @import("desktop_model").tile_drag;
const unsnap_px = @import("snap_model.zig").unsnap_px;
const frameInsets = @import("native_placement.zig").frameInsets;
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Server = c.struct_server;
const Surface = c.struct_surface;
const note = @import("native_state_note.zig").changed;
const alloc = std.heap.c_allocator;
const max_members = 256;
/// Records layout changes for Super+Z, in the whole desktop only.
pub const Change = if (@hasDecl(@import("root"), "Host")) @import("native_layout_undo.zig").Transaction else struct {
    pub fn start(_: *Server, _: []const u32) @This() {
        return .{};
    }
    pub fn end(_: *@This()) void {}
};
const all_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT | c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT |
    c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;

const Entry = struct {
    tree: layout.Tree = .{},
    members: std.ArrayList(layout.Member) = .empty,
    usable: layout.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    gap: u32 = 0,
    identity: u32 = 0,
    valid: bool = false,

    fn deinit(self: *Entry) void {
        self.tree.deinit(alloc);
        self.members.deinit(alloc);
        self.* = .{};
    }

    fn sync(self: *Entry, members: []const layout.Member, usable: layout.Box, gap: u32, identity: u32) bool {
        // A replacement connector must not inherit another display's tree.
        if (self.identity != identity) self.deinit();
        if (self.valid and std.meta.eql(self.usable, usable) and self.gap == gap and self.members.items.len == members.len) {
            var equal = true;
            for (self.members.items, members) |a, b| if (!std.meta.eql(a, b)) {
                equal = false;
                break;
            };
            if (equal) return true;
        }
        self.valid = false;
        self.members.ensureTotalCapacity(alloc, members.len) catch return false;
        self.tree.sync(alloc, members, usable, gap) catch return false;
        self.members.clearRetainingCapacity();
        self.members.appendSliceAssumeCapacity(members);
        self.usable = usable;
        self.gap = gap;
        self.identity = identity;
        self.valid = true;
        return true;
    }
};

const State = struct {
    trees: [workspace.count][c.MAX_HEADS]Entry = @splat(@splat(.{})),
    drag: ?Drag = null,
};

/// A held divider: where it was at the press, and the tree to go back to.
const Drag = struct {
    key: layout.Key,
    slot: usize,
    head: usize,
    identity: u32,
    splits: tile_drag.Splits,
    snapshot: layout.Tree,
    moved: bool = false,
};

fn state(server: *Server) ?*State {
    if (server.automatic_layout_state) |raw| return @ptrCast(@alignCast(raw));
    const new = alloc.create(State) catch return null;
    new.* = .{};
    server.automatic_layout_state = new;
    return new;
}

pub export fn desktop_layout_finish(server: *Server) void {
    const raw = server.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    if (current.drag) |*drag| drag.snapshot.deinit(alloc);
    for (&current.trees) |*group| for (group) |*entry| entry.deinit();
    alloc.destroy(current);
    server.automatic_layout_state = null;
    server.automatic_suspended = 0;
}

pub export fn desktop_layout_enabled(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.automatic_layout;
}

pub export fn desktop_layout_set(raw: *anyopaque, enabled: bool) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.automatic_layout == enabled) return;
    server.automatic_layout = enabled;
    if (comptime @hasDecl(@import("root"), "Host")) @import("native_layout_undo.zig").clear(server);
    note(server);
    // Reconciliation happens in the next real scene pass, not a private
    // renderer timer or a second recursive repaint.
}

/// Members of a tab group hand their place in the tree on with it.
pub fn keyOf(surface: *Surface) layout.Key {
    return .{ .id = leaf(surface) };
}

fn entryOf(server: *Server, id: u32, identity: u64) ?*Entry {
    const current: *State = @ptrCast(@alignCast(server.automatic_layout_state orelse return null));
    for (server.heads[0..server.head_count], 0..) |*head, index| {
        if (head.mode.identity == identity) return &current.trees[id - 1][index];
    }
    return null;
}

/// The split tree of workspace `id` on the display `identity`. The next scene
/// pass changes it, so it is only good until then.
pub fn treeOf(server: *Server, id: u32, identity: u64) ?*const layout.Tree {
    const entry = entryOf(server, id, identity) orelse return null;
    return if (entry.identity == identity) &entry.tree else null;
}

pub fn copyTree(server: *Server, id: u32, identity: u64, allocator: std.mem.Allocator) !layout.Tree {
    return if (treeOf(server, id, identity)) |tree| tree.clone(allocator) else .{};
}

/// Takes `tree`, made with `c_allocator`, unless that display is gone. The
/// next scene pass drops members that are no longer there and admits new ones.
pub fn replaceTree(server: *Server, id: u32, identity: u64, tree: *layout.Tree) void {
    const entry = entryOf(server, id, identity) orelse return;
    entry.tree.deinit(alloc);
    entry.tree = tree.*;
    tree.* = .{};
    entry.identity = @intCast(identity);
    entry.valid = false;
}

fn leaf(surface: *Surface) u64 {
    if (surface.tile_key == 0) surface.tile_key = surface.map_id;
    return surface.tile_key;
}

fn mapped(surface: *const Surface) bool {
    return surface.base != null and isWindow(surface) and surface.map_id != 0 and surface.tree != null;
}

fn covered(surface: *Surface) bool {
    if (surface.maximized or surface.fullscreen) return true;
    if (@hasDecl(c, "xwm_layout_blocked")) {
        if (surface.xwindow != null) return c.xwm_layout_blocked(surface);
    }
    return false;
}

fn floating(surface: *const Surface) bool {
    const app_id = if (surface.app_id != null) std.mem.span(surface.app_id) else "";
    const facts: Floating = .{
        .welcome = std.mem.eql(u8, app_id, @import("session/settings_ids.zig").welcome),
        .override = if (surface.automatic_override) surface.automatic_floating else null,
        .rule = if (surface.window_rules & c.DESKTOP_RULE_FLOAT != 0) true else if (surface.window_rules & c.DESKTOP_RULE_TILE != 0) false else null,
    };
    return facts.decide(AppPolicy{ .surface = surface });
}

/// What the desktop host knows about the window's app.
const AppPolicy = struct {
    surface: *const Surface,

    pub fn saved(self: AppPolicy) ?bool {
        const host = self.surface.server.*.desktop_input;
        if (host == null or self.surface.app_id == null) return null;
        const lookup = host.*.float_choice orelse return null;
        const choice = lookup(host.*.context, self.surface.app_id);
        return if (choice == 0) null else choice > 0;
    }

    pub fn matches(self: AppPolicy) bool {
        const host = self.surface.server.*.desktop_input;
        if (host == null or self.surface.app_id == null) return false;
        return (host.*.float_app orelse return false)(host.*.context, self.surface.app_id);
    }
};

/// Dialogs and fixed-size windows never tile, whatever was chosen.
fn neverTiles(surface: *const Surface) bool {
    return surface.owner != null or membership.floatsBySize(false, surface.window.limits);
}

fn eligible(surface: *const Surface) bool {
    return mapped(surface) and !neverTiles(surface) and surface.tile == 0 and !floating(surface);
}

/// For the window menu, as Classic's `canToggleFloating` and `floatsNow`.
pub export fn window_floating_state(surface: *Surface, out: *c.struct_desktop_window_state) void {
    const server: *Server = surface.server;
    out.tiling = server.automatic_layout and server.automatic_suspended & workspace.bit(workspace.slot(surface)) == 0;
    out.can_float = !neverTiles(surface) and !surface.minimized;
    out.floats = floating(surface) or surface.tile != 0;
}

pub export fn window_toggle_floating(target: ?*Surface) bool {
    const requested = target orelse return false;
    if (neverTiles(requested)) return false;
    const surface = requested;
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !mapped(surface) or !workspace.visible(surface) or surface.minimized or covered(surface)) return false;
    var change = Change.start(server, &.{workspace.slot(surface)});
    defer change.end();
    const was_floating = floating(surface) or surface.tile != 0;
    surface.automatic_floating = !was_floating;
    surface.automatic_override = true;
    if (surface.tile != 0) {
        surface.tile = 0;
        c.window_configure(surface);
    }
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_toggle_floating);
    return true;
}

pub export fn desktop_layout_workspace_toggle(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (!server.automatic_layout or server.locker != null) return false;
    _ = state(server) orelse return false;
    const id = workspace.active(server);
    return desktop_layout_workspace_set(raw, id, server.automatic_suspended & workspace.bit(id) != 0);
}

/// Split placement, or floating, for one workspace while split mode is on.
pub export fn desktop_layout_workspace_set(raw: *anyopaque, id: u32, split: bool) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (id == 0 or id > workspace.count or !server.automatic_layout or server.locker != null) return false;
    _ = state(server) orelse return false;
    const bit = workspace.bit(id);
    if ((server.automatic_suspended & bit == 0) == split) return true;
    var change = Change.start(server, &.{id});
    defer change.end();
    server.automatic_suspended ^= bit;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_desktop_layout_workspace_toggle);
    note(server);
    return true;
}

fn editFor(action: c_int) ?layout.Tree.Edit {
    return switch (action) {
        c.SHORTCUT_LAYOUT_ROTATE => .rotate,
        c.SHORTCUT_LAYOUT_SWAP_LEFT => .{ .swap = .left },
        c.SHORTCUT_LAYOUT_SWAP_RIGHT => .{ .swap = .right },
        c.SHORTCUT_LAYOUT_SWAP_UP => .{ .swap = .up },
        c.SHORTCUT_LAYOUT_SWAP_DOWN => .{ .swap = .down },
        c.SHORTCUT_LAYOUT_RESIZE_LEFT => .{ .resize = .left },
        c.SHORTCUT_LAYOUT_RESIZE_RIGHT => .{ .resize = .right },
        c.SHORTCUT_LAYOUT_RESIZE_UP => .{ .resize = .up },
        c.SHORTCUT_LAYOUT_RESIZE_DOWN => .{ .resize = .down },
        else => null,
    };
}

const Tile = struct { state: *State, slot: usize, head: usize, entry: *Entry, key: layout.Key };

/// The window's place in a live split tree, if it has a tile there now.
fn tileOf(surface: *Surface) ?Tile {
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !eligible(surface) or !workspace.visible(surface) or
        surface.minimized or covered(surface) or server.head_count == 0) return null;
    const current = state(server) orelse return null;
    const slot = workspace.active(server) - 1;
    if (server.automatic_suspended & workspace.bit(slot + 1) != 0) return null;
    const head = headFor(server, surface);
    const entry = &current.trees[slot][head];
    const key: layout.Key = .{ .id = leaf(surface) };
    if (!entry.valid or entry.tree.rectangle(key) == null) return null;
    return .{ .state = current, .slot = slot, .head = head, .entry = entry, .key = key };
}

fn rearrange(server: *Server, entry: *Entry) void {
    entry.tree.arrange(entry.members.items, entry.usable, entry.gap);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
}

pub export fn window_layout_action(target: ?*Surface, action: c_int) bool {
    const surface = target orelse return false;
    const edit = editFor(action) orelse return false;
    if (!surface.server.*.automatic_layout) return false;
    desktop_layout_sync(surface.server);
    const tile = tileOf(surface) orelse return false;
    var change = Change.start(surface.server, &.{@as(u32, @intCast(tile.slot + 1))});
    defer change.end();
    if (!tile.entry.tree.edit(tile.key, edit)) return false;
    rearrange(surface.server, tile.entry);
    return true;
}

/// Hold the dividers behind `edges` of a tile. The next scene pass sends
/// what a drag changes, one configure per window, like any other reflow.
pub export fn window_divider_begin(surface: *Surface, edges: u32) bool {
    const server: *Server = surface.server;
    window_divider_end(server, true);
    if (surface.automatic_box.width == 0) return false;
    desktop_layout_sync(server);
    const tile = tileOf(surface) orelse return false;
    const splits = tile_drag.Splits.hold(&tile.entry.tree, tile.key, .{
        .left = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0,
        .right = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 0,
        .top = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0,
        .bottom = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 0,
    }) orelse return false;
    const snapshot = tile.entry.tree.clone(alloc) catch return false;
    tile.state.drag = .{ .key = tile.key, .slot = tile.slot, .head = tile.head, .identity = tile.entry.identity, .splits = splits, .snapshot = snapshot };
    return true;
}

/// `dx` and `dy` are the whole motion since the press. False once the tile
/// is gone: closed, covered, floated, or on another workspace.
pub export fn window_divider_drag(surface: *Surface, dx: f64, dy: f64) bool {
    const tile = tileOf(surface) orelse return false;
    const drag = if (tile.state.drag) |*held| held else return false;
    if (!std.meta.eql(drag.key, tile.key) or drag.slot != tile.slot or drag.head != tile.head or drag.identity != tile.entry.identity) return false;
    if (!drag.moved and !tile_drag.passes(dx, dy, unsnap_px)) return true;
    drag.moved = true;
    drag.splits.drag(&tile.entry.tree, tile.key, dx, dy);
    rearrange(surface.server, tile.entry);
    return true;
}

pub export fn window_divider_end(server: *Server, cancel: bool) void {
    const raw = server.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    var drag = current.drag orelse return;
    current.drag = null;
    const entry = &current.trees[drag.slot][drag.head];
    if (!cancel or !drag.moved or entry.identity != drag.identity) return drag.snapshot.deinit(alloc);
    entry.tree.deinit(alloc);
    entry.tree = drag.snapshot;
    // The next pass drops members that closed meanwhile.
    entry.valid = false;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
}

fn headFor(server: *Server, surface: *Surface) usize {
    if (surface.automatic_output != 0) for (server.heads[0..server.head_count], 0..) |head, index| {
        if (head.mode.identity == surface.automatic_output) return index;
    };
    return if (surface.visual.primary < server.head_count) surface.visual.primary else 0;
}

/// The display a window is on, and what is usable of it, for its notices.
pub export fn desktop_window_area(raw: *anyopaque, id: u64, area: *c.struct_desktop_window_menu_geometry) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != id or !mapped(surface)) continue;
        const index = headFor(server, surface);
        if (index >= server.head_count) return false;
        const head = &server.heads[index];
        const work = @import("native_output_geometry.zig").usableArea(server, head);
        area.* = .{ .head = @intCast(index), .x = work.x - head.box.x, .y = work.y - head.box.y, .width = work.width, .height = work.height };
        return true;
    }
    return false;
}

fn clear(surface: *Surface) void {
    if (surface.automatic_box.width != 0) _ = c.window_auto_place(surface, .{}, 0);
    surface.automatic_output = 0;
}

// Classic's floor for a Wayland window's titlebar controls.
const control_min_width = 100;

fn member(surface: *Surface) layout.Member {
    const limits = surface.window.limits;
    const frame = frameInsets(surface);
    return layout.Member.fromClient(.{
        .key = .{ .id = leaf(surface) },
        .order = leaf(surface),
        .active = !surface.minimized and !covered(surface),
        .min_width = limits.min_width,
        .min_height = limits.min_height,
        .max_width = limits.max_width,
        .max_height = limits.max_height,
    }, .{
        .control_min_width = if (surface.xwindow == null) control_min_width else 0,
        .horizontal = frame.horizontal,
        .vertical = frame.title + frame.footer,
    });
}

fn before(_: void, a: layout.Member, b: layout.Member) bool {
    return a.order < b.order;
}

pub export fn desktop_layout_sync(server: *Server) void {
    if (server.locker != null) return;
    if (!server.automatic_layout) {
        if (server.automatic_layout_state == null) return;
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| if (mapped(surface)) {
            clear(surface);
            surface.automatic_floating = false;
            surface.automatic_override = false;
        };
        desktop_layout_finish(server);
        return;
    }
    if (server.head_count == 0 or server.head_count > c.MAX_HEADS) return;
    const current = state(server) orelse return;
    const active = workspace.active(server);
    if (server.automatic_suspended & workspace.bit(active) != 0) {
        var visible = wl.Surfaces.init(&server.surfaces);
        while (visible.next()) |surface| {
            if (mapped(surface) and workspace.visible(surface)) clear(surface);
        }
        return;
    }
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!mapped(surface) or !workspace.visible(surface)) continue;
        if (!eligible(surface)) clear(surface);
    }
    const host = server.desktop_input;
    const gap = if (host != null and host.*.window_gap != null) host.*.window_gap.?(host.*.context) else 8;
    for (0..server.head_count) |index| {
        const head = &server.heads[index];
        const area = if (head.usable.width > 0) head.usable else if (index == 0 and server.work_area.width > 0) server.work_area else head.box;
        if (area.width <= 0 or area.height <= 0) continue;
        const usable: layout.Box = geometry.toModel(area);
        var members: [max_members]layout.Member = undefined;
        var count: usize = 0;
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
            const candidate = member(surface);
            // Keep the oldest bounded set even if the surface list is in a
            // different creation order. Overflow remains a floating window.
            if (count == members.len) {
                var newest: usize = 0;
                for (members[1..count], 1..) |item, i| if (item.order > members[newest].order) {
                    newest = i;
                };
                if (candidate.order < members[newest].order) members[newest] = candidate;
            } else {
                members[count] = candidate;
                count += 1;
            }
        }
        std.mem.sort(layout.Member, members[0..count], {}, before);
        membership.finalize(members[0..count]);
        const entry = &current.trees[active - 1][index];
        if (!entry.sync(members[0..count], usable, gap, head.mode.identity)) continue;
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
            const rect = entry.tree.rectangle(.{ .id = leaf(surface) }) orelse {
                // Preserve the last tile intent during temporary covers;
                // the covered window does not occupy a split rectangle.
                if (!surface.minimized and !covered(surface)) clear(surface);
                continue;
            };
            surface.automatic_output = head.mode.identity;
            _ = c.window_auto_place(surface, .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, all_edges);
        }
    }
}
