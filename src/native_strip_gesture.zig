//! Which touchpad gesture moves a strip, as in Classic (`input/gestures.zig`,
//! `input/axis.zig`): three fingers over any place on it, two over an empty
//! one. The gesture stays with the strip it began on until the fingers lift.
//! It moves neither the pointer nor anything a client hears of; a gesture that
//! is not ours goes where it went before.
const std = @import("std");
const c = @import("native_scene");
const rules = @import("desktop_model").strip_motion;
const layouts = @import("native_auto_layout.zig");
const strips = @import("native_strip.zig");
const workspace = @import("native_workspace.zig");
const band = @import("native_band.zig");
const Source = @import("native_strip_motion.zig").Source;
const Server = c.struct_server;
const Seat = c.struct_seat;

pub const Gesture = struct {
    source: Source,
    workspace: u32,
    /// The display's identity.
    output: u32,
    /// A lock or a suspended session ends it.
    epoch: u64,

    /// Its strip, while that shows and the seat may move it.
    pub fn strip(self: *const Gesture, server: *Server) ?*strips.Entry {
        const seat = server.seat orelse return null;
        if (!seat.*.active or server.locker != null or server.guard_view != null or server.failed != 0 or server.capture_suspended or
            self.epoch != server.capture_epoch or workspace.active(server) != self.workspace) return null;
        return layouts.shownStrip(server, self.workspace, self.output);
    }
};

/// Nothing else has the pointer or the keyboard, not even a client that locked
/// the pointer in place.
fn free(seat: *Seat) bool {
    const server: *Server = seat.server;
    if (!seat.active or !seat.inside or seat.buttons != 0 or seat.grab.target != null or seat.transfer != null or
        seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or seat.touch.emulating or c.touch_active(&seat.touch) or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        seat.protocols.active != null or server.locker != null or server.guard_view != null or server.capture_suspended or
        server.failed != 0 or c.popup_grab(server) != null or (server.layer_count != 0 and c.layer_keyboard(server) != null)) return false;
    const host = server.desktop_input orelse return false;
    return host.*.menu_open == null or !host.*.menu_open.?(host.*.context);
}

fn headAt(server: *Server, x: f64, y: f64) ?*c.struct_output_head {
    for (server.heads[0..server.head_count]) |*head| if (c.rediwm_snap_contains(head.box, x, y)) return head;
    return null;
}

fn begin(seat: *Seat, source: Source) bool {
    if (!free(seat)) return false;
    const server: *Server = seat.server;
    const head = headAt(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return false;
    const gesture: Gesture = .{ .source = source, .workspace = workspace.active(server), .output = head.mode.identity, .epoch = server.capture_epoch };
    const entry = gesture.strip(server) orelse return false;
    const slot = layouts.gestureSlot(server) orelse return false;
    slot.* = gesture;
    entry.motion.begin(&entry.strip, source, layouts.nowMs());
    return true;
}

fn update(seat: *Seat, dx: f64, dy: f64) void {
    const server: *Server = seat.server;
    const slot = layouts.gestureSlot(server) orelse return;
    const gesture = slot.* orelse return;
    const entry = gesture.strip(server) orelse return end(seat, true);
    const way = rules.viewDelta(entry.strip.direction == .horizontal, dx, dy, 1);
    entry.motion.by(&entry.strip, way * entry.pan_speed, layouts.nowMs());
    if (entry.motion.due()) c.desktop_changed(server);
}

/// The fingers lifted, or something took the strip away from them.
pub fn end(seat: *Seat, canceled: bool) void {
    const server: *Server = seat.server;
    const slot = layouts.gestureSlot(server) orelse return;
    const gesture = slot.* orelse return;
    slot.* = null;
    const usable = gesture.strip(server);
    // A strip that no longer shows still has to come to rest.
    const entry = usable orelse layouts.anyStrip(server, gesture.workspace, gesture.output) orelse return;
    const selected = if (usable != null) layouts.selectedKey(server) else null;
    const key = entry.motion.end(&entry.strip, canceled or usable == null, selected, entry.center, layouts.nowMs());
    if (usable == null) return;
    if (key) |target| if (layouts.windowOf(server, target)) |surface| {
        _ = c.seat_focus_window_id(seat, surface.map_id);
    };
    if (entry.motion.due()) c.desktop_changed(server);
}

/// The source that holds a strip now.
fn held(seat: *Seat) Source {
    const slot = layouts.gestureSlot(seat.server) orelse return .none;
    return if (slot.*) |gesture| gesture.source else .none;
}

/// Whether the strip has it; otherwise it is the client's.
pub fn swipeBegin(seat: *Seat, fingers: c_int) bool {
    end(seat, false);
    // Not from a client that took the shell's shortcuts, as in Classic.
    return fingers == 3 and seat.shortcuts_active == null and begin(seat, .swipe);
}

pub fn swipeUpdate(seat: *Seat, dx: f64, dy: f64) void {
    if (held(seat) == .swipe) update(seat, dx, dy);
}

pub fn swipeEnd(seat: *Seat, canceled: bool) void {
    if (held(seat) == .swipe) end(seat, canceled);
}

/// No window, panel or window frame is under the pointer.
fn overEmpty(seat: *Seat) bool {
    if (seat.hover != null or seat.panel_hover) return false;
    const x = c.wl_fixed_to_double(seat.x);
    const y = c.wl_fixed_to_double(seat.y);
    if (band.hit(seat.server, x, y) != null) return false;
    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    const view = c.scene_view_at(seat.server, seat.x, seat.y, &sx, &sy) orelse return true;
    return !band.stagedNonClient(view);
}

/// Two fingers scrolled by (dx, dy); neither: they lifted. True if a strip took
/// it, so that nothing else may.
pub fn finger(seat: *Seat, dx: f64, dy: f64) bool {
    const lifted = dx == 0 and dy == 0;
    if (held(seat) != .finger) {
        if (lifted or held(seat) != .none or !overEmpty(seat) or !begin(seat, .finger)) return false;
    }
    if (lifted) end(seat, false) else update(seat, dx, dy);
    return true;
}

/// A tile on its way: the strip under the pointer scrolls near either end of
/// its display, and every other one stops.
pub fn dragEdge(seat: *Seat) void {
    const server: *Server = seat.server;
    const x = c.wl_fixed_to_double(seat.x);
    const y = c.wl_fixed_to_double(seat.y);
    const id = workspace.active(server);
    const now = layouts.nowMs();
    var wake = false;
    for (server.heads[0..server.head_count]) |*head| {
        const entry = layouts.shownStrip(server, id, head.mode.identity) orelse continue;
        const box = entry.strip.viewport;
        const horizontal = entry.strip.direction == .horizontal;
        const at = if (horizontal) x - @as(f64, @floatFromInt(box.x)) else y - @as(f64, @floatFromInt(box.y));
        const length: f64 = @floatFromInt(if (horizontal) box.width else box.height);
        const over = c.rediwm_snap_contains(head.box, x, y);
        entry.motion.scrollEdge(&entry.strip, if (over) rules.edgeSpeed(length, at) else 0, now);
        if (entry.motion.due()) wake = true;
    }
    if (wake) c.desktop_changed(server);
}

/// The drag is over; the view goes back to the selected window.
pub fn dragEnd(server: *Server) void {
    var wake = false;
    for (server.heads[0..server.head_count]) |*head| {
        const entry = layouts.shownStrip(server, workspace.active(server), head.mode.identity) orelse continue;
        wake = wake or entry.motion.dragged;
        entry.motion.drop();
    }
    if (wake) @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
}
