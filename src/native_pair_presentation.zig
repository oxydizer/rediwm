//! Pair visual intent never changes a committed buffer, node position,
//! configure serial or client's logical geometry. The scene consumes it
//! only while both exact manual half intents remain eligible.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const model = @import("desktop_model").paired_presentation;
const geom = @import("desktop_model").geometry;
const Surfaces = @import("native_resource.zig").Surfaces;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Half = c.struct_half_placement;
const Box = c.struct_rediwm_snap;
const installed = @hasDecl(root, "Host");
const fixture = @hasDecl(root, "fixture_band");

pub const Plan = struct {
    client: Box,
    retained: geom.Rect,
    fill: ?model.Strips,
    /// The frame keeps its cut corners meanwhile; the fill lies under its rim.
    shaped: bool = false,
};

pub fn active(server: *const Server) bool {
    return server.pair_presentation.ids[0] != 0 or server.pair_presentation.strip;
}

fn sameIds(server: *const Server, a: u64, b: u64) bool {
    const ids = server.pair_presentation.ids;
    return (ids[0] == a and ids[1] == b) or (ids[0] == b and ids[1] == a);
}

pub fn clear(server: *Server, refuse: bool) void {
    if (!active(server)) return;
    if (comptime @hasDecl(c, "seat_init")) {
        if (refuse) if (server.seat) |seat| {
            if (seat.*.grab.peer != null and seat.*.grab.target != null) seat.*.grab.pair_visual_refused = true;
        };
    }
    if (server.pair_presentation.strip) {
        var it = Surfaces.init(&server.surfaces);
        while (it.next()) |s| unstage(s);
    }
    server.pair_presentation = .{};
}

// ----- windows of a strip, each on its own -----

fn unstage(s: *Surface) void {
    s.staged_edge = 0;
    s.staged_settling = false;
}

/// Shows this window's frame at its tile, whatever size its client has, while
/// a drag moves `edge` and until the client has answered.
pub fn stage(s: *Surface, edge: model.Edge) void {
    if (!stageable(s)) return;
    s.staged_edge = switch (edge) {
        .left => c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT,
        .right => c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
        .top => c.XDG_TOPLEVEL_RESIZE_EDGE_TOP,
        .bottom => c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM,
    };
    s.staged_settling = false;
    s.server.*.pair_presentation.strip = true;
}

fn stagedDirections(s: *const Surface) ?model.Directions {
    return .fromEdge(switch (s.staged_edge) {
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT => .left,
        c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT => .right,
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP => .top,
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM => .bottom,
        else => return null,
    });
}

fn sizeOf(box: Box) model.Size {
    return .{ .width = box.width, .height = box.height };
}

/// From `client`, where the window will be, to where the pixels it has go.
pub fn stagedOffset(s: *Surface, client: Box) model.Offset {
    return model.contentOffset(stagedDirections(s) orelse return .{}, sizeOf(client), sizeOf(c.window_bounds(s)));
}

/// Only a frame of ours can stand in for the client's next size.
fn stageable(s: *Surface) bool {
    return s.top != null and !s.xwayland and s.tree != null and s.map_id != 0 and s.automatic_box.width != 0 and s.tile == 0 and
        !s.minimized and !s.maximized and !s.fullscreen and s.visual.buffer != null and s.visual.buffer.*.image != null and
        s.tree.*.node.enabled and s.window.ack.rim.fixed and stagedClient(s) != null and @import("native_workspace.zig").visible(s);
}

/// The client's place in its tile, within the frame it last agreed to.
fn stagedClient(s: *const Surface) ?Box {
    const rim = s.window.ack.rim;
    return desiredClient(.{ .box = s.automatic_box, .rim_depth = rim.outer + rim.band + rim.inner, .header = rim.header });
}

fn stagedPlan(s: *Surface) ?Plan {
    const directions = stagedDirections(s) orelse return null;
    const client = stagedClient(s) orelse return null;
    const current = c.window_bounds(s);
    const wanted = sizeOf(client);
    const have = sizeOf(current);
    const offset = model.contentOffset(directions, wanted, have);
    // The layout pass has not put it there yet: the next look is the one shown.
    if (@as(i64, client.x) + offset.x != current.x or @as(i64, client.y) + offset.y != current.y) return null;
    const pixels = model.retained(directions, wanted, have) orelse return null;
    const strips = model.fill(directions, wanted, have);
    return .{
        .client = client,
        .retained = .{ .x = client.x + pixels.destination.x, .y = client.y + pixels.destination.y, .width = pixels.destination.width, .height = pixels.destination.height },
        .fill = strips.horizontal orelse strips.vertical,
        .shaped = true,
    };
}

/// Drops the windows that need it no longer, or cannot have it any more. A
/// client may answer with another size than it was asked for.
fn validateStrip(server: *Server) void {
    var left = false;
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        if (s.staged_edge == 0) continue;
        const answered = s.debug_applied_ack_serial == s.debug_configure_serial;
        if (!stageable(s) or (s.staged_settling and answered)) unstage(s) else left = true;
    }
    server.pair_presentation.strip = left;
}

fn find(server: *Server, id: u64) ?*Surface {
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| if (s.map_id == id) return s;
    return null;
}

fn samePair(a: Half, b: Half) bool {
    if (a.tile == b.tile or a.tile < 1 or a.tile > 2 or b.tile < 1 or b.tile > 2 or a.output_id == 0 or a.output_id != b.output_id or
        a.workspace != b.workspace or a.gap != b.gap or !std.meta.eql(a.area, b.area)) return false;
    const left = if (a.tile == 1) a else b;
    const right = if (a.tile == 1) b else a;
    return left.box.y == right.box.y and left.box.height == right.box.height and
        left.box.x == left.base.x and @as(i64, right.box.x) + right.box.width == @as(i64, right.base.x) + right.base.width and
        @as(i64, right.box.x) - (@as(i64, left.box.x) + left.box.width) == @as(i64, right.base.x) - (@as(i64, left.base.x) + left.base.width);
}

fn desiredClient(half: Half) ?Box {
    const b = half.box;
    const d = half.rim_depth;
    if (d <= 0 or half.header < 0 or 2 * @as(i64, d) >= b.width or 2 * @as(i64, d) + half.header >= b.height or b.width > c.MAX_SIDE or b.height > c.MAX_SIDE) return null;
    const x = std.math.cast(i32, @as(i64, b.x) + d) orelse return null;
    const y = std.math.cast(i32, @as(i64, b.y) + d + half.header) orelse return null;
    return .{ .x = x, .y = y, .width = b.width - 2 * d, .height = b.height - 2 * d - half.header };
}

fn geometry(current: Box, half: Half) ?Plan {
    const client = desiredClient(half) orelse return null;
    if (current.width <= 0 or current.height != client.height or current.y != client.y or current.width > c.MAX_SIDE) return null;
    const direction = model.Directions.fromEdge(if (half.tile == 1) .right else .left);
    const wanted: model.Size = .{ .width = client.width, .height = client.height };
    const have: model.Size = .{ .width = current.width, .height = current.height };
    // Both are anchored at the *same* outer edge. A client which supplies
    // incompatible acquisition geometry cannot use this proof path.
    const offset = model.contentOffset(direction, wanted, have);
    if (@as(i64, client.x) + offset.x != current.x or offset.y != 0) return null;
    const pixels = model.retained(direction, wanted, have) orelse return null;
    const x = std.math.cast(i32, @as(i64, client.x) + pixels.destination.x) orelse return null;
    const y = std.math.cast(i32, @as(i64, client.y) + pixels.destination.y) orelse return null;
    return .{ .client = client, .retained = .{ .x = x, .y = y, .width = pixels.destination.width, .height = pixels.destination.height }, .fill = model.fill(direction, wanted, have).horizontal };
}

fn acquiredPolicy(s: *const Surface, half: Half) bool {
    const ack = s.window.ack;
    const tiled = (if (half.tile == 1) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) else c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) |
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    return ack.tiled_edges == tiled and (ack.state == 0 or ack.state == c.XDG_TOPLEVEL_STATE_RESIZING) and
        @as(i64, ack.rim.outer) + ack.rim.band + ack.rim.inner == half.rim_depth and ack.rim.header == half.header;
}

fn eligible(s: *Surface, half: Half) bool {
    if (s.top == null or s.minimized or s.constraint != null or s.visual.buffer == null or s.visual.buffer.*.image == null or
        s.tree == null or !s.tree.*.node.enabled or c.wl_list_empty(&s.children) == 0 or !@import("native_workspace.zig").visible(s)) return false;
    var current_half: Half = .{};
    if (!c.window_half_target(s, &current_half, false) or !std.meta.eql(current_half, half)) return false;
    if (!acquiredPolicy(s, half) or geometry(c.window_bounds(s), half) == null) return false;
    // An installed root with popup children or owned dialogs stays on the
    // ordinary ACK path until native group clipping/input can cover them.
    var it = Surfaces.init(&s.server.*.surfaces);
    while (it.next()) |other| if (other != s and (other.popup.parent == s or other.owner == s or other.parent == s)) return false;
    return true;
}

/// Called only after both configure requests have actually been issued.
/// The fixture calls this same route with actual surface/ACK state.
pub fn publish(server: *Server, a: *Surface, first: Half, b: *Surface, second: Half) bool {
    if (!installed and !fixture) return false;
    if (server.locker != null or server.capture_suspended or a.map_id == 0 or b.map_id == 0 or a == b or !samePair(first, second) or !eligible(a, first) or !eligible(b, second)) {
        clear(server, true);
        return false;
    }
    server.pair_presentation = .{ .ids = .{ a.map_id, b.map_id }, .halves = .{ first, second }, .strip = server.pair_presentation.strip };
    return true;
}

pub fn settle(server: *Server) void {
    if (active(server)) server.pair_presentation.settling = true;
}

fn acquired(s: *Surface, half: Half) bool {
    // The final resize mode has actually been acquired. A later activation
    // configure may carry the same final size, so serial ordering is never
    // inferred from numeric comparison (Wayland serials wrap).
    return acquiredPolicy(s, half) and s.window.ack.state == 0 and std.meta.eql(c.window_bounds(s), desiredClient(half).?);
}

/// Called before rebuilding the stack, while old root/map identities are
/// still meaningful. If either member retires, both visual intents retire.
pub fn validate(server: *Server) void {
    if (!active(server)) return;
    if (server.locker != null or server.capture_suspended or server.failed != 0) return clear(server, true);
    if (server.pair_presentation.strip) validateStrip(server);
    if (server.pair_presentation.ids[0] == 0) return;
    if (installed) {
        const seat: *c.struct_seat = server.seat orelse return clear(server, true);
        if (!seat.active or seat.transfer != null or c.popup_grab(server) != null) return clear(server, true);
        if (seat.grab.target != null) {
            if (server.pair_presentation.settling or seat.grab.peer == null or
                !sameIds(server, seat.grab.target.*.map_id, seat.grab.peer.*.map_id)) return clear(server, true);
        } else if (!server.pair_presentation.settling) return clear(server, true);
    }
    var settled = server.pair_presentation.settling;
    for (server.pair_presentation.ids, server.pair_presentation.halves) |id, half| {
        const s = find(server, id) orelse return clear(server, true);
        if (!eligible(s, half)) return clear(server, true);
        settled = settled and acquired(s, half);
    }
    if (settled) clear(server, false);
}

/// What shows of a surface's pixels while its window's frame has another size.
/// Null: all of them. Subsurfaces go with their window, popups do not.
pub fn retained(s: *Surface) ?geom.Rect {
    if (!active(s.server)) return null;
    var top = s;
    while (top.parent) |parent| top = parent;
    if (top != s and top.staged_edge == 0) return null;
    return (plan(top) orelse return null).retained;
}

pub fn plan(s: *Surface) ?Plan {
    if (!active(s.server)) return null;
    if (s.staged_edge != 0) return stagedPlan(s);
    for (s.server.*.pair_presentation.ids, s.server.*.pair_presentation.halves) |id, half| {
        if (id == s.map_id) return geometry(c.window_bounds(s), half);
    }
    return null;
}

test "anchored pair projection preserves acquired bounds and rejects incompatible anchor" {
    const half = Half{ .box = .{ .x = 450, .y = 8, .width = 340, .height = 560 }, .tile = 2, .rim_depth = 6 };
    const before = Box{ .x = 410, .y = 14, .width = 374, .height = 548 };
    const p = geometry(before, half).?;
    try std.testing.expectEqual(Box{ .x = 456, .y = 14, .width = 328, .height = 548 }, p.client);
    try std.testing.expectEqual(geom.Rect{ .x = 456, .y = 14, .width = 328, .height = 548 }, p.retained);
    try std.testing.expect(p.fill == null);
    var shifted = before;
    shifted.x += 1;
    try std.testing.expect(geometry(shifted, half) == null);
    // A titlebar takes its height from the client only.
    var titled = half;
    titled.header = 40;
    try std.testing.expect(geometry(before, titled) == null);
    try std.testing.expectEqual(Box{ .x = 456, .y = 54, .width = 328, .height = 508 }, geometry(.{ .x = 410, .y = 54, .width = 374, .height = 508 }, titled).?.client);
}
