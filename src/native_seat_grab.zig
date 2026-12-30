// Interactive move and resize. Native client-side decorations are already
// part of the logical client box, so there are no frame insets.
const std = @import("std");
const presentation = @import("native_pair_presentation.zig");
const c = @import("native_scene");
const resize = @import("resize.zig");
const snap = @import("snap_model.zig");
const focus = @import("native_seat_focus.zig");
const border_trace = @import("native_border_input_trace.zig");
const tabs = @import("native_tab_drag.zig");
const root = @import("root");
const layout_undo = @import("native_layout_undo.zig");
pub const band = if (@hasDecl(root, "seat_band_fixture")) root.seat_band_fixture else @import("native_band.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;

fn moveTo(surface: *Surface, box: Box) void {
    // The X server is told of every position.
    if (comptime @hasDecl(c, "xwm_move")) if (surface.xwindow != null) c.xwm_move(surface, box.x, box.y);
    const geometry = surface.window.geometry;
    c.rediwm_node_set_position(
        &surface.tree.*.node,
        c.rediwm_node_coordinate(@as(i64, box.x) - geometry.x),
        c.rediwm_node_coordinate(@as(i64, box.y) - geometry.y),
    );
    @import("native_repaint_origin.zig").emit(surface.server, .seat_grab_move_to);
}

fn offset(base: c_int, delta: i64) c_int {
    return c.rediwm_node_coordinate(base + delta);
}

fn capped(limit: i32) i32 {
    return if (limit == 0 or limit > c.MAX_SIDE) c.MAX_SIDE else limit;
}

fn resized(initial: Box, edges: u32, limits: c.struct_size_limits, dx: f64, dy: f64) Box {
    const snapshot = resize.createSnapshot(0, 0, 0, 0, initial.width, initial.height, 0, 0, 0, .{
        .top = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0,
        .bottom = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 0,
        .left = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0,
        .right = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 0,
    });
    const size = resize.computeDesiredClientSize(snapshot, dx, dy, .{
        .min_width = limits.min_width,
        .min_height = limits.min_height,
        .max_width = capped(limits.max_width),
        .max_height = capped(limits.max_height),
    });
    const moved = resize.computeFramePosition(snapshot, size.width, size.height);
    return .{
        .x = offset(initial.x, moved.x),
        .y = offset(initial.y, moved.y),
        .width = size.width,
        .height = size.height,
    };
}

const Half = c.struct_half_placement;
const Pair = struct { peer: *Surface, half: Half, peer_half: Half };

fn innerEdge(half: Half) u32 {
    return if (half.tile == 1) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
}

fn peerFor(surface: *Surface, edges: u32) ?Pair {
    var half: Half = .{};
    if (!c.window_half_target(surface, &half, true) or edges != innerEdge(half)) return null;
    var found: ?Pair = null;
    var it = @import("native_resource.zig").Surfaces.init(&surface.server.*.surfaces);
    while (it.next()) |peer| {
        if (peer == surface or !focus.mapped(peer)) continue;
        var other: Half = .{};
        if (!c.window_half_target(peer, &other, true) or other.tile == half.tile or other.workspace != half.workspace or other.output_id != half.output_id or other.gap != half.gap or !std.meta.eql(other.area, half.area)) continue;
        const left = if (half.tile == 1) half else other;
        const right = if (half.tile == 1) other else half;
        const gap = @as(i64, right.base.x) - (@as(i64, left.base.x) + left.base.width);
        const separation = @as(i64, right.box.x) - (@as(i64, left.box.x) + left.box.width);
        if (left.box.y != right.box.y or left.box.height != right.box.height or separation != gap) continue;
        if (found != null) return null;
        found = .{ .peer = peer, .half = half, .peer_half = other };
    }
    return found;
}

fn pairCurrent(surface: *Surface, expected: Half) bool {
    var current: Half = .{};
    return focus.mapped(surface) and c.window_visible(surface) and c.window_half_target(surface, &current, false) and std.meta.eql(current, expected);
}

fn finishPair(seat: *Seat, cancel: bool, disappearing: ?*Surface) void {
    const grab = seat.grab;
    seat.grab = .{};
    if (!grab.pair_sent) return;
    defer @import("native_state_note.zig").windows(seat.server);
    var final = true;
    if (grab.target != disappearing) {
        const serial = grab.target.*.debug_configure_serial;
        if (!c.window_half_resize(grab.target, &grab.half, if (cancel) grab.initial else grab.half.box, false)) final = false;
        if (comptime @hasDecl(@import("root"), "Host")) if (grab.target.*.debug_configure_serial == serial) {
            final = false;
        };
    } else final = false;
    if (grab.peer != disappearing) {
        const serial = grab.peer.*.debug_configure_serial;
        if (!c.window_half_resize(grab.peer, &grab.peer_half, if (cancel) grab.peer_initial else grab.peer_half.box, false)) final = false;
        if (comptime @hasDecl(@import("root"), "Host")) if (grab.peer.*.debug_configure_serial == serial) {
            final = false;
        };
    } else final = false;
    if (comptime @hasDecl(@import("root"), "Host")) {
        if (cancel or !final) presentation.clear(seat.server, false) else presentation.settle(seat.server);
    }
}

pub fn validatePair(seat: *Seat) bool {
    const grab = &seat.grab;
    if (grab.peer == null) return true;
    if (pairCurrent(grab.target, grab.half) and pairCurrent(grab.peer, grab.peer_half)) return true;
    finishPair(seat, true, null);
    return false;
}

fn sizeConstraints(limits: c.struct_size_limits) resize.SizeConstraints {
    return .{
        .min_width = limits.min_width,
        .max_width = capped(limits.max_width),
        .min_height = limits.min_height,
        .max_height = capped(limits.max_height),
    };
}

fn halfSnapshot(box: Box, edges: u32, depth: i32) resize.ResizeSnapshot {
    return resize.createSnapshot(0, 0, 0, 0, box.width - 2 * depth, box.height - 2 * depth, 0, 0, 0, .{
        .left = edges == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT,
        .right = edges == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
    });
}

fn resizedHalf(box: Box, edges: u32, width: i32) Box {
    var result = box;
    result.width = width;
    if (edges == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) result.x = offset(box.x, @as(i64, box.width) - width);
    return result;
}

fn updatePair(seat: *Seat, dx: f64) void {
    if (!validatePair(seat)) return;
    const grab = &seat.grab;
    const peer_edge = innerEdge(grab.peer_half);
    const sizes = resize.computeCoupledHorizontalClientSizes(
        halfSnapshot(grab.initial, grab.edges, grab.half.rim_depth),
        halfSnapshot(grab.peer_initial, peer_edge, grab.peer_half.rim_depth),
        dx,
        sizeConstraints(grab.target.*.window.limits),
        sizeConstraints(grab.peer.*.window.limits),
    ) orelse return;
    // A horizontal drag cannot independently clamp either height.
    const active = resizedHalf(grab.initial, grab.edges, sizes.active.width + 2 * grab.half.rim_depth);
    const peer = resizedHalf(grab.peer_initial, peer_edge, sizes.peer.width + 2 * grab.peer_half.rim_depth);
    if (std.meta.eql(active, grab.half.box) and std.meta.eql(peer, grab.peer_half.box)) return;
    const a_serial = grab.target.*.debug_configure_serial;
    const b_serial = grab.peer.*.debug_configure_serial;
    if (!c.window_half_resize(grab.target, &grab.half, active, true)) return finishPair(seat, true, null);
    grab.pair_sent = true;
    grab.half.box = active;
    if (!c.window_half_resize(grab.peer, &grab.peer_half, peer, true)) return finishPair(seat, true, null);
    grab.peer_half.box = peer;
    grab.requested = active;
    if (comptime @hasDecl(@import("root"), "Host")) {
        if (grab.target.*.debug_configure_serial == a_serial or grab.peer.*.debug_configure_serial == b_serial) {
            presentation.clear(seat.server, true);
            grab.pair_visual_refused = true;
        } else if (!grab.pair_visual_refused) {
            if (!presentation.publish(seat.server, grab.target, grab.half, grab.peer, grab.peer_half)) {
                grab.pair_visual_refused = true;
            } else if (!seat.cursor.local) {
                // A nested pointer has no direct-input repaint tail. This
                // changed two-box intent needs the normal coalesced render.
                @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
            }
        }
    }
}

/// A seam or divider lays out every window along it, for every position. It
/// depends only on where the pointer is now, not on the way there.
pub fn gathers(seat: *const Seat) bool {
    return seat.grab.peer != null or seat.grab.divider;
}

pub fn update(seat: *Seat) void {
    const grab = &seat.grab;
    const surface: *Surface = grab.target;
    const dx = c.wl_fixed_to_double(seat.x) - c.wl_fixed_to_double(seat.press_x);
    const dy = c.wl_fixed_to_double(seat.y) - c.wl_fixed_to_double(seat.press_y);
    if (grab.rim_button != 0) return travelRim(seat, dx, dy);
    if (grab.interactive and (dx != 0 or dy != 0)) grab.moved = true;
    if (grab.peer != null) return updatePair(seat, dx);
    if (grab.divider) {
        if (!c.window_divider_drag(surface, dx, dy)) end(seat, true);
        return;
    }
    if (grab.arrange) return arrange(seat, dx, dy);
    if (grab.restore_mode) {
        var x = c.wl_fixed_to_double(seat.x);
        var y = c.wl_fixed_to_double(seat.y);
        if (!grab.restore_started) {
            if (@abs(dx) < snap.unsnap_px and @abs(dy) < snap.unsnap_px) return;
            grab.restore_started = c.window_drag_restore_start(surface, c.wl_fixed_to_double(seat.press_x), c.wl_fixed_to_double(seat.press_y), x, y);
        } else {
            if (grab.interactive) c.window_move_seam(surface, &grab.seam, x, y, &x, &y);
            c.window_drag_restore_update(surface, x, y);
        }
        return;
    }
    if (grab.edges == 0) {
        var x = c.wl_fixed_to_double(seat.x);
        var y = c.wl_fixed_to_double(seat.y);
        if (grab.interactive and grab.moved) c.window_move_seam(surface, &grab.seam, x, y, &x, &y);
        defer if (comptime @hasDecl(root, "Host")) if (grab.interactive and grab.moved) tabs.windowMoved(seat, surface);
        var box = grab.initial;
        box.x = offset(box.x, @intFromFloat(@round(x - c.wl_fixed_to_double(seat.press_x))));
        box.y = offset(box.y, @intFromFloat(@round(y - c.wl_fixed_to_double(seat.press_y))));
        return moveTo(surface, box);
    }
    const box = resized(grab.initial, grab.edges, surface.window.limits, dx, dy);
    if (box.width == grab.requested.width and box.height == grab.requested.height) return;
    grab.requested = box;
    c.window_resize(surface, box, grab.edges, true);
}

/// A press on a segment of the rim is a click until it travels. Then it moves
/// a window that is not a tile, which gets the focus only now.
fn travelRim(seat: *Seat, dx: f64, dy: f64) void {
    if (dx * dx + dy * dy < snap.click_slop_px * snap.click_slop_px) return;
    const surface: *Surface = seat.grab.target;
    band.mark(surface, null);
    seat.grab = .{};
    // The rim of a tile is a control, not a handle.
    if (!band.rimMoves(surface) or !focus.mapped(surface)) return;
    seat.server.*.desktop_selected = false;
    seat.selected = surface;
    startGrab(seat, surface, c.window_bounds(surface), 0, fixedLayout(surface), true, null, .none);
}

/// A tile or column stays where it is until the drop, as in Classic: only the
/// preview moves.
fn arrange(seat: *Seat, dx: f64, dy: f64) void {
    const grab = &seat.grab;
    const surface: *Surface = grab.target;
    if (!c.window_arrange_can(surface)) return end(seat, true);
    if (!grab.restore_started) {
        if (@abs(dx) < snap.unsnap_px and @abs(dy) < snap.unsnap_px) return;
        grab.restore_started = true;
    }
    if (comptime @hasDecl(root, "Host")) {
        tabs.windowMoved(seat, surface);
        @import("native_strip_gesture.zig").dragEdge(seat);
    }
    var target: c.struct_edge_snap = .{};
    if (!candidate(seat, &target)) target = .{};
    if (!std.meta.eql(target, seat.server.*.snap_preview)) @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
}

fn candidate(seat: *Seat, result: *c.struct_edge_snap) bool {
    const grab = &seat.grab;
    const s: *Surface = grab.target orelse return false;
    if (grab.arrange) {
        // Over a tab strip the window joins that one instead.
        if (!seat.active or !seat.inside or !grab.restore_started or seat.transfer != null or c.popup_grab(seat.server) != null or
            seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.server.*.joining_window != 0) return false;
        return c.window_arrange_target(s, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), result);
    }
    if (!seat.active or !seat.inside or !grab.interactive or !grab.moved or grab.edges != 0 or seat.transfer != null or c.popup_grab(seat.server) != null or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or
        (grab.restore_mode and (!grab.restore_started or !s.drag_restore.held or s.drag_restore.pending))) return false;
    if (!grab.restore_mode) {
        const current = c.window_bounds(s);
        if (current.width != grab.initial.width or current.height != grab.initial.height) return false;
    }
    return c.window_edge_target_move(s, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), &grab.seam, result);
}

pub fn previewTarget(raw: [*c]c.struct_server, result: [*c]c.struct_edge_snap) callconv(.c) bool {
    const seat: *Seat = raw.*.seat orelse return false;
    return seat.buttons != 0 and candidate(seat, result);
}

// A disappearing role cannot leave a drop lease pointing into freed memory.
pub fn forget(raw: [*c]Seat, surface: [*c]Surface) callconv(.c) void {
    const seat: *Seat = raw orelse return;
    if (seat.grab.peer != null and (seat.grab.target == surface or seat.grab.peer == surface)) return finishPair(seat, true, surface);
    if (seat.grab.target != surface) return;
    if (comptime @hasDecl(root, "Host")) layout_undo.gestureEnd(seat.server, null, true, null);
    if (seat.grab.divider) c.window_divider_end(seat.server, true);
    const arranging = seat.grab.arrange;
    seat.grab = .{};
    if (comptime @hasDecl(root, "Host")) if (arranging) @import("native_strip_gesture.zig").dragEnd(seat.server);
}

pub fn end(seat: *Seat, cancel: bool) void {
    const trace_before = border_trace.grabBeforeEnd(seat);
    defer border_trace.grabAfterEnd(seat, trace_before, cancel);
    if (comptime @hasDecl(root, "Host")) if (cancel) tabs.cancel(seat.server);
    const held = seat.grab;
    defer if (comptime @hasDecl(root, "Host")) layout_undo.gestureEnd(seat.server, held.target, cancel, if (held.edges != 0 and !held.divider and held.requested.width != 0) held.requested else null);
    if (seat.grab.peer != null) {
        if (validatePair(seat)) finishPair(seat, cancel, null);
        return;
    }
    const grab = seat.grab;
    const server = seat.server;
    const visible = server.*.snap_preview;
    var target: c.struct_edge_snap = .{};
    const drop = !cancel and visible.kind != 0 and candidate(seat, &target) and std.meta.eql(visible, target);
    seat.grab = .{};
    // After the drop: it counts from where the view is now.
    defer if (comptime @hasDecl(root, "Host")) if (grab.arrange) @import("native_strip_gesture.zig").dragEnd(server);
    // Its window may be gone already; the layout still holds the split.
    if (grab.divider) return c.window_divider_end(server, cancel or grab.target == null);
    if (grab.target == null) return;
    defer @import("native_state_note.zig").windows(server);
    const trace = @import("native_cursor_trace.zig");
    if (trace.active()) trace.record("grab_end", "edges={d} moved={d} cancel={d}", .{ grab.edges, @intFromBool(grab.moved), @intFromBool(cancel) });
    band.release(grab.target, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), !cancel and grab.rim_button != 0 and seat.active and seat.inside and seat.buttons == 0 and c.popup_grab(server) == null);
    if (grab.rim_button != 0) return;
    if (grab.arrange) {
        if (cancel) if (comptime @hasDecl(root, "Host")) {
            _ = tabs.windowDropped(seat, grab.target, false);
        };
    } else if (grab.restore_mode) {
        if (grab.restore_started) c.window_drag_restore_end(grab.target, cancel);
    } else if (grab.edges != 0) {
        c.window_resize(grab.target, if (cancel) grab.initial else grab.requested, grab.edges, false);
    } else if (cancel) {
        if (comptime @hasDecl(root, "Host")) _ = tabs.windowDropped(seat, grab.target, false);
        return moveTo(grab.target, grab.initial);
    }
    const joined = if (comptime @hasDecl(root, "Host")) grab.interactive and grab.moved and grab.edges == 0 and tabs.windowDropped(seat, grab.target, true) else false;
    if (drop and !joined and grab.arrange) {
        _ = c.window_arrange_drop(grab.target, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), &target);
    } else if (drop and !joined) _ = c.window_edge_drop_move(grab.target, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), &grab.seam, &target, if (grab.restore_mode) null else &grab.initial);
    // Retire the preview even while the size configure awaits its client.
    if (visible.kind != 0) @import("native_repaint_origin.zig").emit(server, .seat_grab_move_to);
}

fn fixedLayout(surface: *const Surface) bool {
    if (comptime @hasDecl(@import("root"), "Host")) return !band.floating(surface) else {
        const state = surface.window.ack.state;
        return surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0 or surface.window.ack.tiled_edges != 0 or
            state == c.XDG_TOPLEVEL_STATE_MAXIMIZED or state == c.XDG_TOPLEVEL_STATE_FULLSCREEN;
    }
}

// The compositor owns the whole physical press/release pair. No client
// button serial is manufactured and no titlebar protocol is required.
pub fn beginSuperMove(seat: *Seat, surface: *Surface) bool {
    const restore_mode = fixedLayout(surface);
    if (restore_mode and !movable(surface)) return false;
    const box = c.window_bounds(surface);
    if (box.width < 1 or box.height < 1 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return false;
    claimSuper(seat, surface);
    startGrab(seat, surface, box, 0, restore_mode, true, null, .none);
    focus.sync(seat);
    return true;
}

/// Whether a drag can move a window that is not floating.
fn movable(surface: *Surface) bool {
    return arrangeable(surface) or c.window_drag_restore_can(surface);
}

fn arrangeable(surface: *Surface) bool {
    return automatic(surface) and c.window_arrange_can(surface);
}

fn claimSuper(seat: *Seat, surface: *Surface) void {
    seat.band_buttons = true;
    seat.buttons = 1;
    seat.presses +%= 1;
    seat.menu_press_serial = 0;
    seat.press_serial = 0;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    seat.desktop_grab = false;
    seat.server.*.desktop_selected = false;
    seat.selected = surface;
}

fn automatic(surface: *Surface) bool {
    const server = surface.server;
    return surface.automatic_box.width > 0 and surface.automatic_box.height > 0 and
        surface.tile == 0 and !surface.maximized and !surface.fullscreen and !surface.minimized and
        server.*.locker == null and !server.*.capture_suspended and server.*.failed == 0 and !presentation.active(server);
}

pub fn beginSuperDivider(seat: *Seat, surface: *Surface) bool {
    if (!automatic(surface) or seat.grab.peer != null) return false;
    const box = surface.automatic_box;
    const q = resize.selectEdgesFromQuadrant(c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), box.x, box.y, box.width, box.height);
    const edges = (if (q.left) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) else c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) |
        (if (q.top) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP) else c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM);
    // Even an outside edge without a movable split consumes the chord.
    claimSuper(seat, surface);
    _ = beginDivider(seat, surface, edges);
    focus.sync(seat);
    return true;
}

fn beginDivider(seat: *Seat, surface: *Surface, edges: u32) bool {
    if (!seat.active or !seat.inside or seat.buttons == 0 or seat.grab.target != null or
        seat.grab.peer != null or !automatic(surface) or !c.window_divider_begin(surface, edges)) return false;
    startGrab(seat, surface, c.window_bounds(surface), edges, false, true, null, .edge);
    return true;
}

fn traceRefusedMove(edges: u32, reason: []const u8) void {
    const trace = @import("native_cursor_trace.zig");
    if (edges == 0 and trace.active()) trace.record("move_refused", "reason={s}", .{reason});
}

pub fn begin(raw: [*c]Surface, binding: [*c]c.struct_wl_resource, event: u32, edges: u32) callconv(.c) void {
    const surface: *Surface = raw;
    const seat: *Seat = surface.server.*.seat;
    if (c.wl_resource_get_user_data(binding) != @as(?*anyopaque, seat)) return traceRefusedMove(edges, "seat-binding");
    if (event != seat.press_serial) return traceRefusedMove(edges, "press-serial");
    beginHeld(seat, surface, edges);
}

/// Keeps where a press that went to a client takes the pointer.
pub fn trackPress(seat: *Seat, code: u32, pressed: bool) void {
    if (!pressed) {
        if (code == seat.press.button) seat.press.button = 0;
        return;
    }
    seat.last_press = seat.press;
    const root_surface: ?*Surface = seat.hover.*.root;
    seat.press = .{ .window = if (root_surface) |window| window.map_id else 0, .button = code, .left = seat.x, .top = seat.y, .right = seat.x, .bottom = seat.y };
}

pub fn trackMotion(seat: *Seat) void {
    const press = &seat.press;
    if (press.button == 0) return;
    press.left = @min(press.left, seat.x);
    press.top = @min(press.top, seat.y);
    press.right = @max(press.right, seat.x);
    press.bottom = @max(press.bottom, seat.y);
}

/// X numbers the buttons of the wheel too, and so those beyond it from 8.
fn x11Button(code: u32) u32 {
    return switch (code) {
        0x110 => 1,
        0x112 => 2,
        0x111 => 3,
        else => code -% 0x113 +% 8,
    };
}

/// The request belongs to a press that is over: its position is one where the
/// pointer has been with the one before it, and not with this one. A position
/// from nowhere proves nothing, as clients differ in what they send.
fn late(seat: *const Seat, surface: *const Surface, request: *const c.struct_x11_grab_request) bool {
    const Track = struct {
        fn has(press: c.struct_press_track, x: i64, y: i64) bool {
            // The X server rounds, and the client's window may be on its way.
            const slack = c.wl_fixed_from_int(2);
            return press.window != 0 and x >= press.left - slack and x <= press.right + slack and y >= press.top - slack and y <= press.bottom + slack;
        }
    };
    const x = @as(i64, request.x) * 256;
    const y = @as(i64, request.y) * 256;
    return seat.last_press.window == surface.map_id and Track.has(seat.last_press, x, y) and !Track.has(seat.press, x, y);
}

/// `_NET_WM_MOVERESIZE`. X11 has no serial, so the press itself has to be there:
/// one that went to this window, is still held, and was not used yet. What the
/// message says must not speak against it.
pub fn x11(raw: [*c]Surface, asked: [*c]const c.struct_x11_grab_request) callconv(.c) void {
    const surface: *Surface = raw;
    const request: *const c.struct_x11_grab_request = asked;
    const edges = request.edges;
    const server = surface.server;
    const seat: *Seat = server.*.seat orelse return;
    const other = seat.press.button == 0 or (request.button != 0 and request.button != x11Button(seat.press.button));
    if (request.cancel) {
        // Only what it asked for: never a move by the titlebar or Super.
        if (seat.grab.target != surface or !seat.grab.x11_asked) return;
        if (other or late(seat, surface, request)) return traceRefusedMove(edges, "other-press");
        end(seat, true);
        return @import("native_repaint_origin.zig").emit(server, .seat_grab_move_to);
    }
    if (server.*.locker != null or server.*.capture_suspended or server.*.failed != 0) return traceRefusedMove(edges, "locked");
    if (!seat.active or !seat.inside or seat.grab.target != null or seat.transfer != null or c.popup_grab(server) != null) return traceRefusedMove(edges, "busy");
    if (surface.minimized or surface.fullscreen) return traceRefusedMove(edges, "fixed-placement");
    if (seat.press_serial == 0) return traceRefusedMove(edges, "press-serial");
    if (other or late(seat, surface, request)) return traceRefusedMove(edges, "other-press");
    beginHeld(seat, surface, edges);
    if (seat.grab.target == surface) seat.grab.x11_asked = true;
}

fn beginHeld(seat: *Seat, surface: *Surface, edges: u32) void {
    const restore_mode = fixedLayout(surface);
    if (restore_mode and edges == 0 and !movable(surface)) return traceRefusedMove(edges, "fixed-placement");
    if (seat.buttons == 0) return traceRefusedMove(edges, "press-serial");
    if (seat.hover == null or seat.hover.*.root != surface or !focus.mapped(surface)) return traceRefusedMove(edges, "pointer-owner");
    const box = c.window_bounds(surface);
    if (box.width < 1 or box.height < 1 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return traceRefusedMove(edges, "geometry");
    const pair = if (restore_mode and edges != 0) peerFor(surface, edges) else null;
    if (restore_mode and edges != 0 and pair == null) {
        _ = beginDivider(seat, surface, edges);
        return;
    }
    startGrab(seat, surface, box, edges, restore_mode and pair == null, true, pair, .none);
}

pub fn acceptsBandResize(target: band.Hit) bool {
    return target.resize_edges != 0 and (!fixedLayout(target.surface) or peerFor(target.surface, target.resize_edges) != null or automatic(target.surface));
}

pub fn beginBand(seat: *Seat, target: band.Hit, code: u32) void {
    const s = target.surface;
    seat.press_x = seat.x;
    seat.press_y = seat.y;
    seat.desktop_grab = false;
    if (target.title == null and target.resize_edges == 0) {
        // As in Classic, a segment acts on its window without activating it.
        seat.grab = .{ .target = s, .initial = c.window_bounds(s), .interactive = true, .rim_button = code };
        border_trace.grabStart(seat, true);
        band.mark(s, target.slot);
        focus.hover(seat, null);
        c.pointer_sync(seat);
        return focus.sync(seat);
    }
    if (target.seam and automatic(s) and c.window_seam_begin(s, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y))) {
        startGrab(seat, s, c.window_bounds(s), target.resize_edges, false, true, null, .seam);
        return focus.sync(seat);
    }
    seat.server.*.desktop_selected = false;
    seat.selected = s;
    if (target.title) |part| if (titlePress(seat, s, part, code)) return focus.sync(seat);
    if (target.resize_edges != 0) {
        // A settled manual half pair takes priority over a layout split.
        const pair = if (fixedLayout(s)) peerFor(s, target.resize_edges) orelse {
            if (!beginDivider(seat, s, target.resize_edges)) c.window_raise(s);
            focus.sync(seat);
            return;
        } else null;
        startGrab(seat, s, c.window_bounds(s), target.resize_edges, false, true, pair, .none);
    } else {
        startGrab(seat, s, c.window_bounds(s), 0, fixedLayout(s), true, null, .none);
    }
    focus.sync(seat);
}

const TitlePress = struct { id: u64, x: c.wl_fixed_t, y: c.wl_fixed_t, ns: u64 };
var title_press: ?TitlePress = null;

/// Buttons and the icon act on the press, as in Classic. False: the press may move the window.
fn titlePress(seat: *Seat, s: *Surface, part: @FieldType(band.Hit, "title"), code: u32) bool {
    switch (part orelse return false) {
        .control => |kind| {
            title_press = null;
            c.window_raise(s);
            switch (kind) {
                .close => c.window_close(s),
                .maximize => _ = c.window_toggle_mode(s, false),
                .minimize => c.window_minimize(s),
            }
            return true;
        },
        .icon => |box| {
            title_press = null;
            c.window_raise(s);
            // The menu belongs to the focused window.
            focus.sync(seat);
            @import("native_seat_windows.zig").showIconMenu(seat, s, box);
            return true;
        },
        .tab => |over| {
            title_press = null;
            c.window_raise(s);
            focus.sync(seat);
            if (comptime @hasDecl(root, "Host")) {
                // The leading button is the strip's icon: a right press opens the window's menu.
                if (code == 0x111 and over == .leading) {
                    if (band.leadingBox(s)) |box| @import("native_seat_windows.zig").showIconMenu(seat, s, box);
                } else tabs.press(seat, s, over, code);
            }
            return true;
        },
        .title => {
            const press: TitlePress = .{ .id = s.map_id, .x = seat.x, .y = seat.y, .ns = c.frame_time_ns() };
            defer title_press = press;
            const last = title_press orelse return false;
            const reach = c.wl_fixed_from_int(snap.double_click_px);
            if (last.id != press.id or press.ns -% last.ns > snap.double_click_ms * std.time.ns_per_ms or
                @abs(press.x - last.x) > reach or @abs(press.y - last.y) > reach) return false;
            _ = c.window_toggle_mode(s, false);
            return true;
        },
    }
}

const Divider = enum { none, edge, seam };

fn startGrab(seat: *Seat, surface: *Surface, box: Box, edges: u32, restore_mode: bool, interactive: bool, pair: ?Pair, divider: Divider) void {
    if (comptime @hasDecl(root, "Host")) if (interactive) layout_undo.gestureBegin(seat.server, surface, edges != 0, pair != null);
    band.mark(surface, null);
    seat.press_serial = 0;
    seat.grab = .{ .target = surface, .initial = box, .edges = edges, .restore_mode = restore_mode, .interactive = interactive, .divider = divider != .none, .paired = divider == .seam, .arrange = restore_mode and interactive and edges == 0 and divider == .none and pair == null and arrangeable(surface), .seam = .{ .has_previous = interactive, .previous_x = c.wl_fixed_to_double(seat.press_x), .previous_y = c.wl_fixed_to_double(seat.press_y) } };
    if (pair) |p| {
        seat.grab.peer = p.peer;
        seat.grab.half = p.half;
        seat.grab.peer_half = p.peer_half;
        seat.grab.peer_initial = p.peer_half.box;
        seat.grab.initial = p.half.box;
        seat.grab.requested = p.half.box;
    }
    const trace = @import("native_cursor_trace.zig");
    if (trace.active()) trace.record("grab_begin", "edges={d} restore={d} interactive={d}", .{ edges, @intFromBool(restore_mode), @intFromBool(interactive) });
    if (interactive) border_trace.grabStart(seat, false);
    focus.hover(seat, null);
    c.pointer_sync(seat);
    // The handle belongs to both windows: their order and the focus stay.
    if (divider != .seam) c.window_raise(surface);
    if (edges != 0 or restore_mode) @import("native_repaint_origin.zig").emit(surface.server, .seat_grab_start_grab);
    update(seat);
}

// Not a client protocol or a general input injection endpoint. The host
// gates the private connected capability; the shell selects one fixed
// test fixture. Run the ordinary grab update, without manufacturing input
// serials or giving a client authority to issue other input actions.
pub fn benchmark(raw: [*c]c.struct_server, target: [*c]Surface, id: u64, action: c_uint, x: i32, y: i32) callconv(.c) bool {
    const server: *c.struct_server = raw;
    const seat: *Seat = server.seat orelse return false;
    if (action == 3) {
        if (id != 0 and seat.grab.target != null and seat.grab.target.*.map_id == id) {
            end(seat, false);
            focus.sync(seat);
            @import("native_repaint_origin.zig").emit(server, .seat_grab_benchmark);
        }
        return true;
    }
    const surface: *Surface = target orelse return false;
    if (server.move_probe == null or server.locker != null or !seat.active or !seat.inside or seat.buttons != 0 or
        seat.transfer != null or c.popup_grab(server) != null or seat.desktop_grab or seat.panel_grab or
        seat.switcher.count != 0 or seat.switcher_pointer_grab or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or
        seat.touch.emulating or !focus.mapped(surface) or fixedLayout(surface)) return false;
    var box = c.window_bounds(surface);
    if (id == 0 or surface.map_id != id) return false;
    if (action == 4 or action == 5) {
        const edges = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT;
        if (surface.top == null or surface.xwayland or x < 320 or x > 560 or y < 240 or y > 360) return false;
        const px = c.wl_fixed_from_int(128 + x);
        const py = c.wl_fixed_from_int(128 + y);
        if (action == 4) {
            if (seat.grab.target != null or box.width != 320 or box.height != 240 or x != 320 or y != 240) return false;
            box.x = 128;
            box.y = 128;
            moveTo(surface, box);
            c.seat_activate_window(seat, surface);
            seat.x = px;
            seat.y = py;
            seat.press_x = px;
            seat.press_y = py;
            startGrab(seat, surface, box, edges, false, false, null, .none);
            return true;
        }
        if (seat.grab.target != target or seat.grab.edges != edges or seat.grab.initial.x != 128 or seat.grab.initial.y != 128) return false;
        c.seat_motion(seat, null, 0, px, py);
        return seat.grab.requested.width == x and seat.grab.requested.height == y;
    }
    if (box.width != 320 or box.height != 240) return false;
    // Bounded fixture positions and a constant anchor already validated by
    // the caller. Seat motion is logical, never host-device injection.
    const px = c.wl_fixed_from_int(x + 16);
    const py = c.wl_fixed_from_int(y + 16);
    if (action == 1) {
        if (seat.grab.target != null) return false;
        box.x = x;
        box.y = y;
        moveTo(surface, box);
        c.seat_activate_window(seat, surface);
        seat.x = px;
        seat.y = py;
        seat.press_x = px;
        seat.press_y = py;
        startGrab(seat, surface, box, 0, false, false, null, .none);
        return true;
    }
    if (action != 2 or seat.grab.target != target or seat.grab.edges != 0) return false;
    c.seat_motion(seat, null, 0, px, py);
    return true;
}
