//! A single button-owned deadline, then the ordinary manual pair grab.
//! No candidate pointer survives the preview interval.
const std = @import("std");
const c = @import("native_scene");
const policy = @import("magnetic_dock.zig");
const window = @import("native_window.zig");
const focus = @import("native_seat_focus.zig");
const band = @import("native_band.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Half = c.struct_half_placement;
const Box = c.struct_rediwm_snap;

pub fn source(s: *Surface, edges: u32) ?Half {
    var half: Half = .{};
    if (s.server.*.automatic_layout or s.tab_group != null or s.constraint != null or
        !c.window_half_target(s, &half, true) or c.window_modal(s) != s) return null;
    const inner: u32 = if (half.tile == 1) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    if (edges != inner) return null;
    // Even a peer still waiting on configure reserves its side.
    var it = @import("native_resource.zig").Surfaces.init(&s.server.*.surfaces);
    while (it.next()) |other| {
        if (other == s or other.tile == 0 or other.workspace_id != half.workspace or other.map_id == 0) continue;
        var occupied: Half = .{};
        if (!c.window_half_target(other, &occupied, false) or occupied.output_id == half.output_id) return null;
    }
    return half;
}

const Choice = struct { peer: *Surface, half: Half, frame: Box };

fn nearest(seat: *Seat) ?Choice {
    const server: *c.struct_server = seat.server;
    const g = &seat.grab;
    var best: ?Choice = null;
    var distance: i64 = std.math.maxInt(i64);
    var link: *c.struct_wl_list = server.stack.prev;
    while (link != &server.stack) : (link = link.prev) {
        const v: *c.struct_scene_view = @fieldParentPtr("link", link);
        const b: *Surface = v.surface orelse continue;
        if (v != &b.visual or v.outputs == 0 or v.passive or b == g.target) continue;
        const half = window.magneticTarget(b, g.half) orelse continue;
        const frame = band.appliedFrame(b) orelse continue;
        const gap = policy.eligible(g.magnet_id, b.map_id, distance, g.half.tile == 1, g.initial, frame.box) orelse continue;
        distance = gap;
        best = .{ .peer = b, .half = half, .frame = frame.box };
    }
    return best;
}

pub fn begin(seat: *Seat, s: *Surface, edges: u32, nested: bool) bool {
    if (edges == 0 or seat.buttons != 1 or seat.touch.emulating or s.tile == 0) return false;
    const half = source(s, edges) orelse return false;
    const timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(seat.server.*.display), expired, seat) orelse return false;
    if (c.wl_event_source_timer_update(timer, policy.preview_ms) < 0) {
        _ = c.wl_event_source_remove(timer);
        return false;
    }
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    seat.grab = .{
        .target = s, .initial = half.box, .half = half, .edges = edges, .interactive = true,
        .magnet_timer = timer, .magnet_source = s.map_id, .grid_nested = nested,
        .magnet_revision = seat.server.*.capture_layout_revision,
    };
    band.mark(s, null);
    focus.hover(seat, null);
    c.pointer_sync(seat);
    focus.sync(seat);
    return true;
}

fn repaint(seat: *Seat) void {
    @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
}

pub fn stop(seat: *Seat) void {
    const timer = seat.grab.magnet_timer orelse return;
    _ = c.wl_event_source_remove(timer);
    const visible = seat.grab.magnet_id != 0;
    seat.grab = .{};
    if (visible) repaint(seat);
}

pub fn preview(seat: *Seat, result: *c.struct_edge_snap) bool {
    const g = &seat.grab;
    if (g.magnet_id == 0 or g.target == null or seat.server.*.capture_layout_revision != g.magnet_revision) return false;
    result.* = .{ .box = g.peer_half.box, .kind = g.peer_half.tile + 1, .output_id = g.half.output_id };
    return true;
}

fn expired(data: ?*anyopaque) callconv(.c) c_int {
    const seat: *Seat = @ptrCast(@alignCast(data.?));
    if (!advance(seat)) stop(seat);
    return 0;
}

fn advance(seat: *Seat) bool {
    const server: *c.struct_server = seat.server;
    const g = &seat.grab;
    const a: *Surface = g.target orelse return false;
    if (!seat.active or !seat.inside or seat.buttons != 1 or !seat.band_buttons or seat.touch.emulating or
        seat.x != seat.press_x or seat.y != seat.press_y or seat.transfer != null or seat.protocols.active != null or
        server.locker != null or server.capture_suspended or c.popup_grab(server) != null or
        server.capture_layout_revision != g.magnet_revision or a.map_id != g.magnet_source or
        !std.meta.eql(g.half, source(a, g.edges) orelse return false)) return false;
    const choice = nearest(seat) orelse return false;
    if (g.magnet_id == 0) {
        if (c.wl_event_source_timer_update(g.magnet_timer, policy.join_ms) < 0) return false;
        g.magnet_id = choice.peer.map_id;
        g.peer_half = choice.half;
        g.peer_initial = choice.frame;
        repaint(seat);
        return true;
    }
    var expected: c.struct_edge_snap = .{};
    if (!preview(seat, &expected) or !std.meta.eql(expected, server.snap_preview) or
        !std.meta.eql(choice.frame, g.peer_initial) or !std.meta.eql(choice.half, g.peer_half) or
        !window.dockMagnetic(choice.peer, choice.half)) return false;
    _ = c.wl_event_source_remove(g.magnet_timer);
    g.magnet_timer = null;
    g.peer = choice.peer;
    g.peer_initial = choice.half.box;
    g.requested = g.initial;
    @import("native_layout_undo.zig").gestureBegin(server, a, true, true);
    @import("native_state_note.zig").windows(server);
    repaint(seat);
    return true;
}
