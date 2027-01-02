//! A single deadline belongs to the live inner-edge grab. Only map IDs
//! survive between preview and docking, never a borrowed floating surface.
const std = @import("std");
const c = @import("native_scene");
const policy = @import("desktop_model").magnetic;
const snap = @import("snap_model.zig");
const focus = @import("native_seat_focus.zig");
const native = @import("native_window.zig");
const band = @import("native_band.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
const Half = c.struct_half_placement;

fn available(s: *Surface) bool {
    return s.top != null and s.root == s and !s.xwayland and s.owner == null and
        !s.minimized and !s.fullscreen and !s.maximized and !s.tab_hidden and
        !s.drag_restore.pending and !s.drag_restore.held and s.automatic_box.width == 0 and
        focus.mapped(s) and c.window_visible(s) and c.window_modal(s) == s;
}

pub fn anchor(s: *Surface, edges: u32) ?Half {
    var half: Half = .{};
    if (s.server.*.automatic_layout or s.server.*.locker != null or !available(s) or
        !c.window_half_target(s, &half, true) or !std.meta.eql(half.box, half.base)) return null;
    const edge: u32 = if (half.tile == 1) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    return if (edges == edge) half else null;
}

fn destination(half: Half) Box {
    return snap.tileRect(Box, half.area, if (half.tile == 1) .right else .left, half.gap);
}

fn frame(s: *Surface) Box {
    return if (band.appliedFrame(s)) |f| f.box else c.window_bounds(s);
}

// The taskbar list is stable across raises. Resolve exact ties in scene order.
fn above(s: *Surface, other: *Surface) bool {
    const node = &s.tree.*.node;
    const peer = &other.tree.*.node;
    if (node.parent == null or node.parent != peer.parent) return false;
    var link = node.link.prev;
    while (link != &node.parent.*.children) : (link = link.*.prev) {
        if (link == &peer.link) return true;
    }
    return false;
}

fn select(seat: *Seat) ?*Surface {
    const grab = &seat.grab;
    const top: *Surface = grab.target;
    const half = grab.half;
    const right = half.tile == 1;
    const rect = destination(half);
    var best: ?*Surface = null;
    var rank: ?policy.Rank = null;
    var it = @import("native_resource.zig").Surfaces.init(&seat.server.*.surfaces);
    while (it.next()) |s| {
        if (s == top or s.top == null or s.workspace_id != top.workspace_id or !focus.mapped(s)) continue;
        if (s.visual.primary != top.visual.primary or !std.meta.eql(c.output_area(s, false), half.area)) continue;
        if (s.tile == 3 - half.tile) return null;
        if (s.tile != 0 or (grab.magnet_id != 0 and grab.magnet_id != s.map_id) or !available(s)) continue;
        if (native.bandTileCommand(s, if (right) .right else .left) != .manual) continue;
        const b = frame(s);
        const score = policy.rank(rect, right, b.x, b.y, b.width, b.height) orelse continue;
        if (score.betterThan(rank) or (std.meta.eql(score, rank.?) and above(s, best.?))) {
            rank = score;
            best = s;
        }
    }
    return best;
}

fn repaint(seat: *Seat) void {
    @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
}

pub fn stop(seat: *Seat) void {
    const grab = &seat.grab;
    if (grab.magnet_timer) |timer| _ = c.wl_event_source_remove(timer);
    grab.magnet_timer = null;
    if (grab.magnet_id != 0) {
        grab.magnet_id = 0;
        repaint(seat);
    }
}

pub fn arm(seat: *Seat, half: Half) void {
    seat.grab.half = half;
    const loop = c.wl_display_get_event_loop(seat.server.*.display);
    const timer = c.wl_event_loop_add_timer(loop, expired, seat) orelse return;
    seat.grab.magnet_timer = timer;
    if (c.wl_event_source_timer_update(timer, policy.preview_ms) < 0) stop(seat);
}

pub fn holding(seat: *Seat, dx: f64, dy: f64) bool {
    const grab = &seat.grab;
    if (grab.peer != null or grab.half.tile == 0) return false;
    if (dx * dx + dy * dy < snap.click_slop_px * snap.click_slop_px) return true;
    stop(seat);
    const current = anchor(grab.target, grab.edges) orelse return true;
    if (!std.meta.eql(current, grab.half)) return true;
    grab.half = .{};
    native.restoreFloating(grab.target, grab.initial);
    return false;
}

pub fn preview(seat: *Seat, result: *c.struct_edge_snap) bool {
    if (seat.grab.magnet_id == 0) return false;
    const half = seat.grab.half;
    result.* = .{ .output_id = half.output_id, .kind = 4 - half.tile, .box = destination(half) };
    return true;
}

pub fn highlights(server: *c.struct_server) [2]Box {
    const empty: [2]Box = @splat(.{});
    const seat: *Seat = server.seat orelse return empty;
    if (seat.grab.magnet_id == 0) return empty;
    const peer = select(seat) orelse return empty;
    const half = seat.grab.half;
    var boxes = [2]Box{ half.box, frame(peer) };
    for (&boxes, 0..) |*box, i| {
        const width = @min(3, box.width);
        if ((i == 0) == (half.tile == 1)) box.x += box.width - width;
        box.width = width;
    }
    return boxes;
}

fn expired(data: ?*anyopaque) callconv(.c) c_int {
    const seat: *Seat = @ptrCast(@alignCast(data.?));
    const grab = &seat.grab;
    var rearmed = false;
    defer if (!rearmed) stop(seat);
    if (!seat.active or !seat.inside or seat.buttons == 0 or grab.target == null or c.popup_grab(seat.server) != null) return 0;
    const half = anchor(grab.target, grab.edges) orelse return 0;
    if (!std.meta.eql(half, grab.half)) return 0;
    const peer = select(seat) orelse return 0;
    if (grab.magnet_id == 0) {
        grab.magnet_id = peer.map_id;
        rearmed = c.wl_event_source_timer_update(grab.magnet_timer, policy.dock_ms) == 0;
        repaint(seat);
        return 0;
    }
    grab.magnet_origin = c.window_bounds(peer);
    if (!c.window_tile_step(peer, if (half.tile == 1) c.SHORTCUT_TILE_RIGHT else c.SHORTCUT_TILE_LEFT)) return 0;
    var other: Half = .{};
    if (!c.window_half_target(peer, &other, false) or other.output_id != half.output_id or !std.meta.eql(other.box, destination(half))) {
        native.restoreFloating(peer, grab.magnet_origin);
        return 0;
    }
    grab.peer = peer;
    grab.peer_half = other;
    grab.peer_initial = other.box;
    grab.initial = half.box;
    grab.requested = half.box;
    grab.magnet_joined = true;
    @import("native_layout_undo.zig").joined(seat.server, peer);
    @import("native_state_note.zig").windows(seat.server);
    return 0;
}
