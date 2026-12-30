//! Automatic split placement for the opt-in desktop. Policy is shared with
//! the wlroots compositor; only membership and XDG configure transport differ.
const std = @import("std");
const c = @import("native_scene");
const geometry = @import("native_model_geometry.zig");
const layout = @import("auto_layout.zig");
const strips = @import("native_strip.zig");
const seams = @import("native_seam.zig");
const scroll = @import("scroll_layout.zig");
const targets = @import("scroll_targets.zig");
const membership = @import("tiling_membership.zig");
const Floating = @import("desktop_model").floating;
const tile_drag = @import("desktop_model").tile_drag;
const unsnap_px = @import("snap_model.zig").unsnap_px;
const anim = @import("ui").anim;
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
    /// Where the workspace scrolls; the tree is kept for its return.
    strip: strips.Entry = .{},

    fn deinit(self: *Entry) void {
        self.tree.deinit(alloc);
        self.strip.deinit();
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

const Gesture = @import("native_strip_gesture.zig").Gesture;
const State = struct {
    /// Scene passes started from the layout within one another.
    nested: u8 = 0,
    /// Within the pass that a frame is made from; its time, the same in every
    /// pass started from it.
    painting: bool = false,
    now: i64 = 0,
    gesture: ?Gesture = null,
    trees: [workspace.count][c.MAX_HEADS]Entry = @splat(@splat(.{})),
    drag: ?Drag = null,
};

/// A held divider: where it was at the press, and the tree to go back to.
const Drag = struct {
    key: layout.Key,
    slot: usize,
    head: usize,
    identity: u32,
    held: union(enum) {
        split: struct { splits: tile_drag.Splits, snapshot: layout.Tree },
        /// The edges of a strip window: its column's width, or its share of it.
        strip: struct { edges: tile_drag.StripEdges, snapshot: scroll.Strip },
        /// The handle between two of them: one gets what the other gives.
        seam: struct { seam: seams.Seam, snapshot: scroll.Strip },
    },
    moved: bool = false,

    fn deinit(self: *Drag) void {
        switch (self.held) {
            inline else => |*held| held.snapshot.deinit(alloc),
        }
    }
};

const installed = @hasDecl(@import("root"), "Host");

/// The clock of the desktop's animations. Scene tools have no desktop, and
/// nothing in them glides.
pub fn nowMs() i64 {
    return if (comptime installed) anim.nowMs() else 0;
}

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
    if (current.drag) |*drag| drag.deinit();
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

pub const Kind = enum { floating, split, scrolling };

/// How workspace `id` arranges its windows on a tiled desktop.
pub fn kindOf(server: *const Server, id: u32) Kind {
    const bit = workspace.bit(id);
    if (server.automatic_suspended & bit != 0) return .floating;
    if (server.automatic_strip & bit != 0) return .scrolling;
    return if (server.automatic_scrolling and server.automatic_split & bit == 0) .scrolling else .split;
}

/// The layout workspace `id` has of its own; null where it follows the mode.
pub fn choiceOf(server: *const Server, id: u32) ?Kind {
    const bit = workspace.bit(id);
    if (server.automatic_suspended & bit != 0) return .floating;
    if (server.automatic_strip & bit != 0) return .scrolling;
    return if (server.automatic_split & bit != 0) .split else null;
}

pub fn choose(server: *Server, id: u32, choice: ?Kind) void {
    const bit = workspace.bit(id);
    server.automatic_suspended &= ~bit;
    server.automatic_strip &= ~bit;
    server.automatic_split &= ~bit;
    switch (choice orelse return) {
        .floating => server.automatic_suspended |= bit,
        .scrolling => server.automatic_strip |= bit,
        .split => server.automatic_split |= bit,
    }
}

pub export fn desktop_layout_scrolling(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.automatic_scrolling;
}

/// Between the tiled modes, as in Classic: workspaces that follow the mode
/// change, and entering Scrolling takes their snapped and floating windows in.
pub export fn desktop_layout_set_scrolling(raw: *anyopaque, scrolling: bool) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.automatic_scrolling == scrolling) return;
    server.automatic_scrolling = scrolling;
    if (!server.automatic_layout) return;
    if (comptime @hasDecl(@import("root"), "Host")) @import("native_layout_undo.zig").clear(server);
    if (scrolling) {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!mapped(surface) or surface.owner != null or choiceOf(server, workspace.slot(surface)) != null) continue;
            surface.automatic_override = false;
            surface.automatic_floating = false;
            release(surface);
        }
    }
    note(server);
}

/// Lets go of a manual snap, so that the layout can take the window.
fn release(surface: *Surface) void {
    if (surface.tile == 0 or surface.maximized or surface.fullscreen) return;
    surface.automatic_override = false;
    surface.automatic_floating = false;
    surface.tile = 0;
    surface.manual_snap_output = 0;
    surface.manual_half = .{};
    if (floating(surface) or neverTiles(surface)) c.window_configure(surface);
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

pub fn stripOf(server: *Server, id: u32, identity: u64) ?*const scroll.Strip {
    const entry = entryOf(server, id, identity) orelse return null;
    return if (entry.identity == identity) &entry.strip.strip else null;
}

/// The view of a strip, or where it is on its way to.
pub fn restingView(server: *Server, id: u32, identity: u64) f64 {
    const entry = entryOf(server, id, identity) orelse return 0;
    return entry.strip.motion.settlingTo() orelse entry.strip.strip.view;
}

/// The strip of workspace `id` on the display `identity`, if one shows there.
pub fn shownStrip(server: *Server, id: u32, identity: u64) ?*strips.Entry {
    if (!server.automatic_layout or workspace.active(server) != id or kindOf(server, id) != .scrolling) return null;
    const strip = anyStrip(server, id, identity) orelse return null;
    return if (strip.valid) strip else null;
}

pub fn anyStrip(server: *Server, id: u32, identity: u64) ?*strips.Entry {
    const entry = entryOf(server, id, identity) orelse return null;
    return if (entry.identity == identity) &entry.strip else null;
}

/// Whether the strip of this window still moves by itself.
pub fn stripMoves(surface: *Surface) bool {
    const entry = stripWith(surface) orelse return false;
    return entry.strip.motion.moves();
}

/// Where the gesture that moves a strip is kept.
pub fn gestureSlot(server: *Server) ?*?Gesture {
    const current: *State = @ptrCast(@alignCast(server.automatic_layout_state orelse return null));
    return &current.gesture;
}

/// Whether a strip moves and waits for no frame.
pub fn motionDue(server: *Server) bool {
    if (server.locker != null or server.capture_suspended or !server.automatic_layout) return false;
    for (server.heads[0..server.head_count]) |*head| {
        if (shownStrip(server, workspace.active(server), head.mode.identity)) |strip| if (strip.motion.due()) return true;
    }
    return false;
}

/// Display `head` shows a new frame, the clock of the strip on it. True if
/// that moves on.
pub fn motionPresented(server: *Server, head: usize) bool {
    if (head >= server.head_count or server.failed != 0) return false;
    const strip = anyStrip(server, workspace.active(server), server.heads[head].mode.identity) orelse return false;
    strip.motion.awaited = false;
    return motionDue(server);
}

/// As `replaceTree`. The view is navigation, not layout: it stays, unless
/// `view` brings one along.
pub fn replaceStrip(server: *Server, id: u32, identity: u64, strip: *scroll.Strip, view: ?f64) void {
    const entry = entryOf(server, id, identity) orelse return;
    const at = view orelse entry.strip.strip.view;
    const area = entry.strip.area;
    entry.strip.deinit();
    // The same display: the windows slide to their places.
    entry.strip.area = area;
    entry.strip.strip = strip.*;
    entry.strip.strip.view = at;
    strip.* = .{};
    entry.identity = @intCast(identity);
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

/// Whether the window is a tile of a split layout that shows now.
pub fn inSplit(surface: *Surface) bool {
    return tileOf(surface) != null;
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
    // Floating, or back to the desktop mode's layout.
    return desktop_layout_workspace_set(raw, id, if (kindOf(server, id) == .floating) c.WORKSPACE_LAYOUT_MODE else c.WORKSPACE_LAYOUT_FLOATING);
}

/// The layout of one workspace while the desktop is tiled.
pub export fn desktop_layout_workspace_set(raw: *anyopaque, id: u32, wanted: c.enum_desktop_workspace_layout) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (id == 0 or id > workspace.count or !server.automatic_layout or server.locker != null) return false;
    _ = state(server) orelse return false;
    const choice: ?Kind = switch (wanted) {
        c.WORKSPACE_LAYOUT_FLOATING => .floating,
        c.WORKSPACE_LAYOUT_SPLIT => .split,
        c.WORKSPACE_LAYOUT_SCROLLING => .scrolling,
        else => null,
    };
    if (choiceOf(server, id) == choice) return true;
    const previous = kindOf(server, id);
    var change = Change.start(server, &.{id});
    defer change.end();
    choose(server, id, choice);
    if (previous != .scrolling and kindOf(server, id) == .scrolling) {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| if (mapped(surface) and surface.owner == null and workspace.slot(surface) == id) release(surface);
    }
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

const Tile = struct { state: *State, slot: usize, head: usize, entry: *Entry, key: layout.Key, strip: bool = false };

/// The window's place in a live split tree, if it has a tile there now.
fn tileOf(surface: *Surface) ?Tile {
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !eligible(surface) or !workspace.visible(surface) or
        surface.minimized or covered(surface) or server.head_count == 0) return null;
    const current = state(server) orelse return null;
    const slot = workspace.active(server) - 1;
    if (kindOf(server, slot + 1) != .split) return null;
    const head = headFor(server, surface);
    const entry = &current.trees[slot][head];
    const key: layout.Key = .{ .id = leaf(surface) };
    if (!entry.valid or entry.tree.rectangle(key) == null) return null;
    return .{ .state = current, .slot = slot, .head = head, .entry = entry, .key = key };
}

/// As `tileOf`, for a window in a strip.
fn stripTile(surface: *Surface) ?Tile {
    const entry = stripWith(surface) orelse return null;
    if (covered(surface)) return null;
    const server: *Server = surface.server;
    return .{ .state = state(server) orelse return null, .slot = workspace.active(server) - 1, .head = headFor(server, surface), .entry = entry, .key = keyOf(surface), .strip = true };
}

fn rearrange(server: *Server, entry: *Entry) void {
    entry.tree.arrange(entry.members.items, entry.usable, entry.gap);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
}

pub export fn window_layout_action(target: ?*Surface, action: c_int) bool {
    const surface = target orelse return false;
    if (!surface.server.*.automatic_layout) return false;
    desktop_layout_sync(surface.server);
    if (kindOf(surface.server, workspace.slot(surface)) == .scrolling) return stripAction(surface, action);
    const edit = editFor(action) orelse return false;
    const tile = tileOf(surface) orelse return false;
    var change = Change.start(surface.server, &.{@as(u32, @intCast(tile.slot + 1))});
    defer change.end();
    if (!tile.entry.tree.edit(tile.key, edit)) return false;
    rearrange(surface.server, tile.entry);
    return true;
}

pub fn stripEntry(surface: *Surface) ?*strips.Entry {
    return if (stripWith(surface)) |entry| &entry.strip else null;
}

/// The seam that a drag holds.
pub fn heldSeam(server: *Server) ?seams.Seam {
    const current: *const State = @ptrCast(@alignCast(server.automatic_layout_state orelse return null));
    const drag = current.drag orelse return null;
    return if (drag.held == .seam) drag.held.seam.seam else null;
}

/// The strip that has the window's column, if it shows on this workspace now.
fn stripWith(surface: *Surface) ?*Entry {
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !eligible(surface) or !workspace.visible(surface) or
        surface.minimized or server.head_count == 0) return null;
    const id = workspace.active(server);
    if (kindOf(server, id) != .scrolling) return null;
    const current = state(server) orelse return null;
    const entry = &current.trees[id - 1][headFor(server, surface)];
    return if (entry.strip.valid and entry.strip.strip.rectangle(keyOf(surface)) != null) entry else null;
}

fn stripAction(surface: *Surface, code: c_int) bool {
    const server: *Server = surface.server;
    const entry = stripWith(surface) orelse return false;
    if (covered(surface)) return false;
    const head = &server.heads[headFor(server, surface)];
    const preferences = strips.Preferences.of(server, head, workArea(server, head) orelse return false);
    const action = strips.actionFor(code, &preferences) orelse return false;
    var change = Change.start(server, &.{workspace.active(server)});
    defer change.end();
    const done = targets.act(&entry.strip.strip, alloc, keyOf(surface), action) catch return false;
    if (!done) return false;
    entry.strip.valid = false;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
}

/// The window an arrow key moves the focus to from `selected` on a scrolling
/// workspace. Null: it does not scroll, and the arrow goes by position.
/// The window itself: there is none on that side.
pub fn stripNeighbor(server: *Server, selected: ?*Surface, arrow: targets.Arrow) ?*Surface {
    if (!server.automatic_layout or kindOf(server, workspace.active(server)) != .scrolling) return null;
    desktop_layout_sync(server);
    const from = @constCast(workspace.owner(selected orelse return null));
    const entry = stripWith(from) orelse return null;
    const strip = &entry.strip.strip;
    const next = strip.neighbor(keyOf(from), targets.stepFor(strip.direction, arrow)) orelse return from;
    return windowOf(server, next) orelse from;
}

/// Gives the members of a strip that shows, which `keys` names, a new order.
pub fn reorderStrip(server: *Server, id: u32, identity: u64, keys: []const layout.Key) bool {
    const entry = shownStrip(server, id, identity) orelse return false;
    if (entry.motion.holds()) return false;
    var members: std.ArrayList(layout.Member) = .empty;
    defer members.deinit(alloc);
    for (keys) |key| members.append(alloc, entry.strip.getMember(key) orelse return false) catch return false;
    if (!@import("scroll_layout_geometry.zig").reorderMembers(&entry.strip, alloc, members.items)) return false;
    entry.valid = false;
    note(server);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
}

/// The window that shows for a member of a strip.
pub fn windowOf(server: *Server, key: layout.Key) ?*Surface {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (eligible(surface) and !surface.tab_hidden and workspace.visible(surface) and leaf(surface) == key.id) return surface;
    }
    return null;
}

/// Hold the dividers behind `edges` of a tile. The next scene pass sends
/// what a drag changes, one configure per window, like any other reflow.
pub export fn window_divider_begin(surface: *Surface, edges: u32) bool {
    const server: *Server = surface.server;
    window_divider_end(server, true);
    if (surface.automatic_box.width == 0) return false;
    desktop_layout_sync(server);
    const tile = stripTile(surface) orelse tileOf(surface) orelse return false;
    const held: @import("desktop_model").geometry.Edges = .{
        .left = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0,
        .right = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 0,
        .top = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0,
        .bottom = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 0,
    };
    // Made whole before it is stored: an early return would leave a part of it
    // behind, which the next press would free.
    const drag: Drag = .{ .key = tile.key, .slot = tile.slot, .head = tile.head, .identity = tile.entry.identity, .held = if (tile.strip) .{ .strip = .{
        .edges = tile_drag.StripEdges.hold(&tile.entry.strip.strip, tile.key, held) orelse return false,
        .snapshot = tile.entry.strip.strip.clone(alloc) catch return false,
    } } else .{ .split = .{
        .splits = tile_drag.Splits.hold(&tile.entry.tree, tile.key, held) orelse return false,
        .snapshot = tile.entry.tree.clone(alloc) catch return false,
    } } };
    tile.state.drag = drag;
    return true;
}

pub export fn window_seam_begin(surface: *Surface, x: f64, y: f64) bool {
    const server: *Server = surface.server;
    window_divider_end(server, true);
    desktop_layout_sync(server);
    const tile = stripTile(surface) orelse return false;
    const seam = seams.at(surface, x, y) orelse return false;
    tile.state.drag = .{ .key = tile.key, .slot = tile.slot, .head = tile.head, .identity = tile.entry.identity, .held = .{ .seam = .{
        .seam = seam,
        .snapshot = tile.entry.strip.strip.clone(alloc) catch return false,
    } } };
    return true;
}

/// Every window that a seam resizes shows its new frame at once, over the
/// pixels its client has now.
fn stageSeam(server: *Server, strip: *const scroll.Strip, seam: seams.Seam) void {
    for (strip.columns.items) |column| for (column.cells.items) |cell| {
        const edge = @import("scroll_resize_seam.zig").movingEdge(strip, seam, cell.member.key) orelse continue;
        const surface = windowOf(server, cell.member.key) orelse continue;
        if (covered(surface)) continue;
        @import("native_pair_presentation.zig").stage(surface, edge);
    };
}

/// `dx` and `dy` are the whole motion since the press. False once the tile
/// is gone: closed, covered, floated, or on another workspace.
pub export fn window_divider_drag(surface: *Surface, dx: f64, dy: f64) bool {
    const tile = stripTile(surface) orelse tileOf(surface) orelse return false;
    const drag = if (tile.state.drag) |*held| held else return false;
    if (!std.meta.eql(drag.key, tile.key) or drag.slot != tile.slot or drag.head != tile.head or drag.identity != tile.entry.identity) return false;
    if (!drag.moved and !tile_drag.passes(dx, dy, unsnap_px)) return true;
    drag.moved = true;
    switch (drag.held) {
        .split => |held| {
            if (tile.strip) return false;
            held.splits.drag(&tile.entry.tree, tile.key, dx, dy);
            rearrange(surface.server, tile.entry);
        },
        .strip => |held| {
            if (!tile.strip) return false;
            const strip = &tile.entry.strip.strip;
            held.edges.drag(strip, tile.key, .from(strip.direction == .horizontal, dx, dy));
            tile.entry.strip.valid = false;
            @import("native_repaint_origin.zig").emit(surface.server, .auto_layout_window_layout_action);
        },
        .seam => |*held| {
            if (!tile.strip) return false;
            const server: *Server = surface.server;
            // Either can be maximized meanwhile, or close.
            if (seams.members(server, held.seam) == null) return true;
            const strip = &tile.entry.strip.strip;
            const delta: tile_drag.StripDelta = .from(strip.direction == .horizontal, dx, dy);
            if (!@import("scroll_resize_seam.zig").resize(strip, &held.snapshot, held.seam, if (held.seam.along) delta.along else delta.across)) return true;
            stageSeam(server, strip, held.seam);
            tile.entry.strip.valid = false;
            @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
        },
    }
    return true;
}

pub export fn window_divider_end(server: *Server, cancel: bool) void {
    const raw = server.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    var drag = current.drag orelse return;
    current.drag = null;
    const entry = &current.trees[drag.slot][drag.head];
    if (!cancel or !drag.moved or entry.identity != drag.identity) {
        // Its windows go back to the sizes that their clients have.
        if (drag.held == .seam and drag.moved) @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
        return drag.deinit();
    }
    // The next pass drops members that closed meanwhile.
    switch (drag.held) {
        .split => |held| {
            entry.tree.deinit(alloc);
            entry.tree = held.snapshot;
            entry.valid = false;
        },
        inline .strip, .seam => |held| {
            entry.strip.strip.deinit(alloc);
            entry.strip.strip = held.snapshot;
            entry.strip.valid = false;
        },
    }
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
}

/// Where a dragged tile or column would go: private copies, so that nothing
/// live changes before the drop.
const Arrival = struct {
    from: Tile,
    head: usize,
    layout: union(enum) { split: layout.Tree, strip: scroll.Strip },
    /// What the user will see there.
    box: c.struct_rediwm_snap,

    fn deinit(self: *Arrival) void {
        switch (self.layout) {
            inline else => |*copy| copy.deinit(alloc),
        }
    }
};

fn laidOut(surface: *Surface) ?Tile {
    return stripTile(surface) orelse tileOf(surface);
}

fn arrivalAt(surface: *Surface, x: f64, y: f64) !?Arrival {
    const server: *Server = surface.server;
    const from = laidOut(surface) orelse return null;
    const index = for (server.heads[0..server.head_count], 0..) |*head, i| {
        if (c.rediwm_snap_contains(head.box, x, y)) break i;
    } else return null;
    const head = &server.heads[index];
    const entry = &from.state.trees[from.slot][index];
    if (entry.identity != head.mode.identity) return null;
    if (from.strip) {
        const target = &entry.strip.strip;
        if (!entry.strip.valid) return null;
        const source = &from.entry.strip.strip;
        const moving = source.getMember(from.key) orelse return null;
        const place = target.dropAt(@intFromFloat(x), @intFromFloat(y), if (index == from.head) from.key else null) orelse return null;
        const preferences = strips.Preferences.of(server, head, workArea(server, head) orelse return null);
        const arrival = (try targets.arrive(alloc, target, moving, place, targets.arrivalWidth(source, from.key, preferences.options.width))) orelse return null;
        return .{ .from = from, .head = index, .layout = .{ .strip = arrival.strip }, .box = landingBox(&arrival, from.key, preferences.center, head) };
    }
    if (!entry.valid) return null;
    const own = from.entry.tree.rectangle(from.key) orelse return null;
    if (index == from.head and own.containsPoint(x, y)) return null;
    var nearest: tile_drag.Nearest(layout.Key, u64) = .{};
    for (entry.members.items) |other| {
        if (std.meta.eql(other.key, from.key)) continue;
        nearest.consider(other.key, other.order, entry.tree.rectangle(other.key) orelse continue, x, y);
    }
    const at: ?layout.Placement = if (nearest.window) |anchor| blk: {
        const side = tile_drag.sideOf(entry.tree.rectangle(anchor).?, x, y);
        break :blk .{ .anchor = anchor, .axis = side.axis, .before = side.before };
    } else if (index == from.head) return null else null;
    var arrival = (try tile_drag.arrive(alloc, &entry.tree, from.entry.tree.getMember(from.key) orelse return null, at, entry.usable, entry.gap)) orelse return null;
    // Refuse a place that would push another tile out.
    for (entry.members.items) |other| {
        if (entry.tree.rectangle(other.key) == null or arrival.tree.rectangle(other.key) != null) continue;
        arrival.tree.deinit(alloc);
        return null;
    }
    const rect = arrival.rect;
    return .{ .from = from, .head = index, .layout = .{ .split = arrival.tree }, .box = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height } };
}

/// What shows of an arrival on its display. The window has the focus, so the
/// drop scrolls it into view.
fn landingBox(arrival: *const targets.Arrival, key: layout.Key, center: scroll.Center, head: *const c.struct_output_head) c.struct_rediwm_snap {
    const rect = targets.landing(arrival, key, center);
    const box = head.box;
    const shown = rect.intersection(.{ .x = box.x, .y = box.y, .width = box.width, .height = box.height }) orelse rect;
    return .{ .x = shown.x, .y = shown.y, .width = shown.width, .height = shown.height };
}

/// The undo entry of one window control. Only the desktop keeps one.
pub const Control = if (@hasDecl(@import("root"), "Host")) @import("native_layout_undo.zig").Control else struct {
    pub fn start(_: *Surface) @This() {
        return .{};
    }
    pub fn end(_: *@This()) void {}
};

/// Whether an edge snap of this floating window enters a strip, as Classic's
/// `snapsIntoStrip`.
pub fn snapsIntoStrip(surface: *Surface) bool {
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !mapped(surface) or !workspace.visible(surface) or kindOf(server, workspace.active(server)) != .scrolling) return false;
    if (surface.minimized or covered(surface) or neverTiles(surface) or surface.tile != 0 or !floating(surface)) return false;
    return surface.app_id == null or !std.mem.eql(u8, std.mem.span(surface.app_id), @import("session/settings_ids.zig").welcome);
}

const Snap = struct { entry: *Entry, arrival: targets.Arrival, box: c.struct_rediwm_snap };

fn stripSnapAt(surface: *Surface, index: usize, tile: @import("snap_model.zig").Tile) !?Snap {
    const server: *Server = surface.server;
    if (!snapsIntoStrip(surface) or index >= server.head_count) return null;
    const head = &server.heads[index];
    const current = state(server) orelse return null;
    const entry = &current.trees[workspace.active(server) - 1][index];
    if (!entry.strip.valid or entry.identity != head.mode.identity) return null;
    const preferences = strips.Preferences.of(server, head, workArea(server, head) orelse return null);
    const arrival = (try targets.arriveSnap(alloc, &entry.strip.strip, strips.bounded(member(surface)), tile, preferences.options.width)) orelse return null;
    return .{ .entry = entry, .arrival = arrival, .box = landingBox(&arrival, keyOf(surface), preferences.center, head) };
}

/// Where a snap to `tile` on a display would show the window. Null: the strip
/// cannot take it.
pub fn stripSnapBox(surface: *Surface, index: usize, tile: @import("snap_model.zig").Tile) ?c.struct_rediwm_snap {
    var found = (stripSnapAt(surface, index, tile) catch return null) orelse return null;
    found.arrival.strip.deinit(alloc);
    return found.box;
}

/// Gives the window its column there. `floating_box` is where it floats again.
pub fn stripSnap(surface: *Surface, index: usize, tile: @import("snap_model.zig").Tile, floating_box: c.struct_rediwm_snap) bool {
    const server: *Server = surface.server;
    const found = (stripSnapAt(surface, index, tile) catch return false) orelse return false;
    found.entry.strip.strip.deinit(alloc);
    found.entry.strip.strip = found.arrival.strip;
    found.entry.strip.valid = false;
    surface.restore = floating_box;
    surface.automatic_output = server.heads[index].mode.identity;
    surface.automatic_override = true;
    surface.automatic_floating = false;
    rememberReturn(surface, tile, null);
    note(server);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
}

const band_commands = @import("window_strip_command.zig");
const quarter = @import("scroll_quarter_restore.zig");
const Segment = @import("snap_model.zig").Tile;

fn idOf(key: ?layout.Key) u64 {
    return if (key) |value| value.id else 0;
}

/// Remembers the segment that put the window here and the column it left.
pub fn rememberReturn(surface: *Surface, tile: ?Segment, column: ?quarter.Return) void {
    surface.strip_return = .{};
    const slot = tile orelse return;
    surface.strip_return = .{ .slot = @as(u32, @backingInt(slot)) + 1, .workspace = workspace.slot(surface), .output = surface.automatic_output };
    const saved = column orelse return;
    const to = &surface.strip_return;
    to.column = true;
    to.vertical = saved.direction == .vertical;
    to.after = saved.side == .after;
    to.width = saved.width;
    to.previous = idOf(saved.previous);
    to.next = idOf(saved.next);
    to.partner = saved.partner.id;
}

pub const Remembered = struct { tile: Segment, column: ?quarter.Return };

/// Null on another workspace or display than the one it was made on.
pub fn remembered(surface: *const Surface) ?Remembered {
    const from = &surface.strip_return;
    if (from.slot == 0 or from.workspace != workspace.slot(surface) or from.output != surface.automatic_output) return null;
    return .{ .tile = @fromBackingInt(@intCast(from.slot - 1)), .column = if (from.column) .{
        .direction = if (from.vertical) .vertical else .horizontal,
        .width = from.width,
        .previous = if (from.previous != 0) .{ .id = from.previous } else null,
        .next = if (from.next != 0) .{ .id = from.next } else null,
        .partner = .{ .id = from.partner },
        .side = if (from.after) .after else .before,
    } else null };
}

/// A resolved native Border tile carries only stable identities. The same
/// command is checked again after taking the undo snapshot (which can reflow).
pub const BandTile = union(enum) {
    manual,
    unavailable,
    strip: StripBand,
};
pub const StripBand = struct {
    plan: band_commands.Plan,
    workspace: u32,
    output: u64,
    source_map: u64,
    neighbor_map: u64,
    last_map: u64,
};

fn bandNeighbor(server: *Server, key: ?layout.Key) ?u64 {
    const wanted = key orelse return 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |candidate| {
        if (!eligible(candidate) or candidate.tab_hidden or !workspace.visible(candidate)) continue;
        if (candidate.tile_key == wanted.id or (candidate.tile_key == 0 and candidate.map_id == wanted.id)) return candidate.map_id;
    }
    return null;
}

/// Pure availability probe: do not allocate a new layout state, take a
/// snapshot or change the native surface's layout key while painting a rim.
pub fn bandTile(surface: *Surface, tile: @import("snap_model.zig").Tile) BandTile {
    const server: *Server = surface.server;
    const id = workspace.slot(surface);
    if (!server.automatic_layout or kindOf(server, id) != .scrolling) return .manual;
    if (server.locker != null or !mapped(surface) or !workspace.visible(surface) or surface.minimized or surface.fullscreen or
        surface.owner != null or c.window_modal(surface) != surface or server.head_count == 0) return .unavailable;
    const automatic = eligible(surface) and !covered(surface);
    // A pending layout pass is not permission to turn an automatic member
    // into a manual viewport tile. Wait for its actual strip placement.
    if (automatic and surface.automatic_box.width == 0) return .unavailable;
    const in_strip = surface.automatic_box.width != 0 and automatic;
    const may_snap = in_strip or snapsIntoStrip(surface);
    if (!may_snap) return .manual;
    const float_override: ?bool = if (surface.automatic_override) surface.automatic_floating else null;
    if (!in_strip and @import("window_command_model.zig").screenQuarter(.floating, float_override, tile)) return .manual;
    const head = &server.heads[headFor(server, surface)];
    const output = head.mode.identity;
    const entry = shownStrip(server, id, output) orelse return .unavailable;
    if (entry.motion.holds()) return .unavailable;
    const key: layout.Key = .{ .id = if (surface.tile_key != 0) surface.tile_key else surface.map_id };
    if (in_strip and entry.strip.rectangle(key) == null) return .unavailable;
    const moving = strips.bounded(memberWithKey(surface, key));
    const width = targets.arrivalWidth(&entry.strip, key, entry.options.width);
    const repeated = if (in_strip) remembered(surface) else null;
    const result = if (repeated != null and repeated.?.tile == tile)
        band_commands.resolveRepeated(alloc, &entry.strip, moving, tile, repeated.?.column, width)
    else
        band_commands.resolve(alloc, &entry.strip, moving, tile, in_strip, may_snap, float_override, entry.center, width);
    return switch (result) {
        .manual => .manual,
        .unavailable => .unavailable,
        .ready => |plan| .{ .strip = .{
            .plan = plan,
            .workspace = id,
            .output = output,
            .source_map = surface.map_id,
            .neighbor_map = bandNeighbor(server, plan.neighbor) orelse return .unavailable,
            .last_map = bandNeighbor(server, plan.last) orelse return .unavailable,
        } },
    };
}

/// Both a rim click and a Start preview use this execution path. A claimed
/// but unavailable slot cannot fall through to a manual screen snap.
pub fn runBandStrip(surface: *Surface, expected: StripBand) bool {
    const server: *Server = surface.server;
    if (server.locker != null or c.popup_grab(server) != null or c.window_modal(surface) != surface) return false;
    if (comptime @hasDecl(c, "seat_init")) if (server.seat) |seat| {
        if (!seat.*.active or seat.*.buttons != 0 or seat.*.grab.target != null or seat.*.transfer != null or c.touch_active(&seat.*.touch)) return false;
    };
    var change = Change.start(server, &.{expected.workspace});
    defer change.end();
    desktop_layout_sync(server);
    const current = bandTile(surface, expected.plan.tile);
    if (current != .strip or !std.meta.eql(current.strip, expected)) return false;
    const entry = shownStrip(server, expected.workspace, expected.output) orelse return false;
    const key = expected.plan.source;
    switch (expected.plan.action) {
        .float => {
            @import("native_window.zig").floatFromStrip(surface);
            note(server);
            @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
            return true;
        },
        .column, .member => if (!band_commands.exchange(&entry.strip, expected.plan)) return false,
        .join, .snap, .restore_column => |action| {
            const moving = strips.bounded(memberWithKey(surface, key));
            const width = targets.arrivalWidth(&entry.strip, key, entry.options.width);
            const prepared = (band_commands.arrival(alloc, &entry.strip, moving, expected.plan, width) catch return false) orelse return false;
            // Do not overwrite the original floating geometry when a tiled
            // window moves or joins another column.
            if (surface.restore.width == 0 or surface.restore.height == 0) surface.restore = c.window_bounds(surface);
            const tile = expected.plan.tile;
            const home = if (action == .restore_column or tile == .left or tile == .right) null else quarter.Return.fromSnap(&entry.strip, &prepared.strip, key);
            entry.strip.deinit(alloc);
            entry.strip = prepared.strip;
            surface.tile_key = key.id;
            surface.automatic_output = @intCast(expected.output);
            surface.automatic_override = true;
            surface.automatic_floating = false;
            rememberReturn(surface, if (action == .restore_column) null else tile, home);
        },
    }
    entry.valid = false;
    note(server);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
}

/// Whether the window has a tile or column now that a drag can move.
pub export fn window_arrange_can(surface: *Surface) bool {
    return laidOut(surface) != null;
}

pub export fn window_arrange_target(surface: *Surface, x: f64, y: f64, result: *c.struct_edge_snap) bool {
    var arrival = (arrivalAt(surface, x, y) catch return false) orelse return false;
    defer arrival.deinit();
    result.* = .{ .output_id = surface.server.*.heads[arrival.head].mode.identity, .kind = c.EDGE_SNAP_LAYOUT, .box = arrival.box };
    return true;
}

/// Puts the window where `expected`, the preview shown last, says. False if
/// the layout has changed since. The grab records it for undo.
pub export fn window_arrange_drop(surface: *Surface, x: f64, y: f64, expected: *const c.struct_edge_snap) bool {
    const server: *Server = surface.server;
    var arrival = (arrivalAt(surface, x, y) catch return false) orelse return false;
    const identity = server.heads[arrival.head].mode.identity;
    if (!std.meta.eql(expected.*, c.struct_edge_snap{ .output_id = identity, .kind = c.EDGE_SNAP_LAYOUT, .box = arrival.box })) {
        arrival.deinit();
        return false;
    }
    const from = arrival.from;
    const entry = &from.state.trees[from.slot][arrival.head];
    // It leaves one display and arrives on the other in the same pass.
    switch (arrival.layout) {
        .split => |tree| {
            if (arrival.head != from.head) from.entry.tree.remove(alloc, from.key);
            from.entry.valid = false;
            entry.tree.deinit(alloc);
            entry.tree = tree;
            entry.valid = false;
        },
        .strip => |strip| {
            if (arrival.head != from.head) from.entry.strip.strip.remove(alloc, from.key);
            from.entry.strip.valid = false;
            entry.strip.strip.deinit(alloc);
            entry.strip.strip = strip;
            entry.strip.valid = false;
        },
    }
    surface.automatic_output = identity;
    // Dragged elsewhere in the strip: no segment stands for it now.
    surface.strip_return = .{};
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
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
    surface.strip_return = .{};
}

// Classic's floor for a window's titlebar controls.
const control_min_width = 100;

fn member(surface: *Surface) layout.Member {
    return memberWithKey(surface, keyOf(surface));
}

fn memberWithKey(surface: *Surface, key: layout.Key) layout.Member {
    const limits = surface.window.limits;
    const frame = frameInsets(surface);
    return layout.Member.fromClient(.{
        .key = key,
        .order = key.id,
        .active = !surface.minimized and !covered(surface),
        .min_width = limits.min_width,
        .min_height = limits.min_height,
        .max_width = limits.max_width,
        .max_height = limits.max_height,
    }, .{
        .control_min_width = control_min_width,
        .horizontal = frame.horizontal,
        .vertical = frame.title + frame.footer,
    });
}

/// As `member`, but a maximized or fullscreen window keeps its column and
/// fills the display there. X11 ones cover the strip, as they do split tiles.
fn stripMember(surface: *Surface) layout.Member {
    var result = strips.bounded(member(surface));
    if (surface.minimized or surface.top == null or surface.xwayland) return result;
    if (surface.fullscreen) result.cover = .fullscreen else if (surface.maximized) result.cover = .maximized;
    result.active = true;
    return result;
}

fn workArea(server: *Server, head: *const c.struct_output_head) ?c.struct_rediwm_snap {
    const area = if (head.usable.width > 0) head.usable else if (head.index == 0 and server.work_area.width > 0) server.work_area else head.box;
    return if (area.width <= 0 or area.height <= 0) null else area;
}

/// The strip column of the window the user has selected, or of its owner. One
/// that is about to get the focus counts: the seat picks only from windows
/// that show.
pub fn selectedKey(server: *Server) ?layout.Key {
    if (comptime !@hasDecl(c, "seat_init")) return null else {
        const seat = server.seat orelse return null;
        const waits = server.map_focus != 0 and (seat.*.grab.target != null or seat.*.transfer != null);
        const pending: ?*Surface = if (server.pending_focus == 0 or waits) null else blk: {
            var surfaces = wl.Surfaces.init(&server.surfaces);
            while (surfaces.next()) |surface| if (surface.map_id == server.pending_focus) break :blk surface;
            break :blk null;
        };
        const selected: *Surface = pending orelse (seat.*.selected orelse return null);
        const owner: *Surface = @constCast(workspace.owner(selected));
        return if (mapped(owner) and workspace.visible(owner)) keyOf(owner) else null;
    }
}

/// Binds the windows of a strip and their dialogs to its display, and lets go
/// of all others. True if anything changed.
fn bindOutputs(server: *Server) bool {
    var changed = false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!mapped(surface) or !workspace.visible(surface)) continue;
        const owner: *Surface = @constCast(workspace.owner(surface));
        const output = if (stripWith(owner) != null) server.heads[headFor(server, owner)].mode.identity else 0;
        if (surface.strip_output == output) continue;
        surface.strip_output = output;
        changed = true;
    }
    return changed;
}

fn before(_: void, a: layout.Member, b: layout.Member) bool {
    return a.order < b.order;
}

/// A lock, a hidden workspace, or a removed display retires only window
/// transition offsets. The existing strip view and gesture lifecycle is unchanged.
pub fn cancelInvisibleSlides(server: *Server) void {
    const raw = server.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    const active = workspace.active(server);
    const visible = server.locker == null and !server.capture_suspended and server.automatic_layout and kindOf(server, active) == .scrolling;
    for (&current.trees, 1..) |*group, id| {
        for (group, 0..) |*entry, index| {
            if (!visible or id != active or index >= server.head_count or
                entry.identity != server.heads[index].mode.identity)
                entry.strip.motion.cancelSlides();
        }
    }
}

/// Minimize can be followed by restore before the next scene pass.
pub fn cancelWindowSlide(surface: *Surface) void {
    if (surface.tile_key == 0) return;
    const raw = surface.server.*.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    for (&current.trees) |*group| for (group) |*entry| entry.strip.motion.arrive(surface.tile_key);
}

pub export fn desktop_layout_sync(server: *Server) void {
    cancelInvisibleSlides(server);
    if (server.locker != null) return;
    const moved = arrange(server);
    const bound = bindOutputs(server);
    if (comptime installed) @import("native_chip_order.zig").follow(server);
    // The pass that called this has collected the scene already. Collect it
    // again in the same dispatch; the second time nothing moves.
    if (moved or bound) again(server);
}

/// The layout of the frame that is being made. Only here does a strip that
/// moves ask for the frame after it.
pub fn paint(server: *Server) void {
    const raw = server.automatic_layout_state orelse return desktop_layout_sync(server);
    const current: *State = @ptrCast(@alignCast(raw));
    const outer = !current.painting;
    if (outer) current.now = nowMs();
    current.painting = true;
    desktop_layout_sync(server);
    // The desktop may have left its layout meanwhile.
    if (server.automatic_layout_state) |left| if (outer) {
        @as(*State, @ptrCast(@alignCast(left))).painting = false;
    };
}

/// Collects the scene once more in this dispatch. One pass settles a strip and
/// the next one its focus; a window that never gets where it should must not
/// go on for good.
fn again(server: *Server) void {
    const current = state(server) orelse return;
    if (current.nested >= 4) return;
    current.nested += 1;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    // The desktop may have left its layout meanwhile.
    if (server.automatic_layout_state) |raw| {
        const left: *State = @ptrCast(@alignCast(raw));
        left.nested -|= 1;
    }
}

/// Once the focus is settled: a strip shows the column that has it now. A new
/// window, for one, gets the focus only after the layout made room for it.
pub fn follow(server: *Server) void {
    if (server.locker != null or !server.automatic_layout or kindOf(server, workspace.active(server)) != .scrolling) return;
    const key = selectedKey(server) orelse return;
    const current = state(server) orelse return;
    for (current.trees[workspace.active(server) - 1][0..@min(server.head_count, c.MAX_HEADS)]) |*entry| {
        if (entry.strip.strip.rectangle(key) == null) continue;
        if (entry.strip.shown == null or !std.meta.eql(entry.strip.shown.?, key)) again(server);
        return;
    }
}

/// True if a strip moved windows on its own, with no commit to wait for.
fn arrange(server: *Server) bool {
    if (!server.automatic_layout) {
        if (server.automatic_layout_state == null) return false;
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| if (mapped(surface)) {
            clear(surface);
            surface.automatic_floating = false;
            surface.automatic_override = false;
        };
        desktop_layout_finish(server);
        return false;
    }
    if (server.head_count == 0 or server.head_count > c.MAX_HEADS) return false;
    const current = state(server) orelse return false;
    const active = workspace.active(server);
    const kind = kindOf(server, active);
    if (kind == .floating) {
        var visible = wl.Surfaces.init(&server.surfaces);
        while (visible.next()) |surface| {
            if (mapped(surface) and workspace.visible(surface)) clear(surface);
        }
        return false;
    }
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!mapped(surface) or !workspace.visible(surface)) continue;
        if (!eligible(surface)) clear(surface);
    }
    // A gesture whose strip was taken away, by a lock for one, ends here, as
    // do two fingers that went quiet.
    if (comptime installed) if (current.gesture) |*gesture| {
        const strip = gesture.strip(server);
        if (strip == null or strip.?.motion.quiet(nowMs())) @import("native_strip_gesture.zig").end(server.seat, strip == null);
    };
    const selected = selectedKey(server);
    var moved = false;
    const now = if (current.painting) current.now else nowMs();
    const host = server.desktop_input;
    const gap = if (host != null and host.*.window_gap != null) host.*.window_gap.?(host.*.context) else 8;
    for (0..server.head_count) |index| {
        const head = &server.heads[index];
        const area = workArea(server, head) orelse continue;
        const usable: layout.Box = geometry.toModel(area);
        var members: [max_members]layout.Member = undefined;
        var count: usize = 0;
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
            const candidate = if (kind == .scrolling) stripMember(surface) else member(surface);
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
        if (kind == .scrolling) {
            if (entry.identity != head.mode.identity) entry.deinit();
            entry.identity = head.mode.identity;
            if (!entry.strip.sync(members[0..count], usable, gap, strips.Preferences.of(server, head, area), selected, if (installed) now else null)) continue;
            // A held edge moves its neighbors at once, as the pointer does.
            const slides = entry.strip.slides and current.drag == null;
            surfaces = wl.Surfaces.init(&server.surfaces);
            while (surfaces.next()) |surface| {
                if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
                const rect = entry.strip.strip.rectangle(keyOf(surface)) orelse {
                    if (!surface.minimized and !covered(surface)) clear(surface);
                    continue;
                };
                surface.automatic_output = head.mode.identity;
                if (remembered(surface) == null) surface.strip_return = .{};
                // Not one that was elsewhere: new, floating, hidden, or on another display.
                if (strips.place(surface, rect, all_edges, &entry.strip, slides and surface.strip_output == head.mode.identity)) moved = true;
                // It has been asked for its last size, and may have answered:
                // then no commit follows that would look at it again.
                if (surface.staged_edge != 0 and !surface.staged_settling and current.drag == null) {
                    surface.staged_settling = true;
                    moved = true;
                }
            }
            if (current.painting) {
                if (entry.strip.motion.placed()) {
                    server.frame_pending |= @as(u32, 1) << @intCast(index);
                    entry.strip.ran = true;
                } else if (entry.strip.ran) {
                    // Those that wait for its windows to rest look again.
                    entry.strip.ran = false;
                    note(server);
                }
            }
            continue;
        }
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
    return moved;
}
