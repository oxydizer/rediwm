//! Input touchpad gestures: pinch, swipe and hold.

const std = @import("std");
const Input = @import("../Input.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Pointer = @import("../Pointer.zig");
const resize = @import("../resize.zig");
const scene_data = @import("../scene_data.zig");
const scroll_motion = @import("../scroll_motion.zig");
const zone_gesture = @import("../zone_gesture.zig");
const Output = @import("../Output.zig");

pub fn cursorFrame(listener: *wl.Listener(*wlr.Cursor), _: *wlr.Cursor) void {
    const input: *Input = @fieldParentPtr("cursor_frame", listener);
    input.seat.pointerNotifyFrame();
}

pub fn cursorSwipeBegin(listener: *wl.Listener(*wlr.Pointer.event.SwipeBegin), event: *wlr.Pointer.event.SwipeBegin) void {
    const input: *Input = @fieldParentPtr("cursor_swipe_begin", listener);
    input.handleSwipeBegin(event.time_msec, event.fingers);
}

pub fn cursorSwipeUpdate(listener: *wl.Listener(*wlr.Pointer.event.SwipeUpdate), event: *wlr.Pointer.event.SwipeUpdate) void {
    const input: *Input = @fieldParentPtr("cursor_swipe_update", listener);
    input.handleSwipeUpdate(event.time_msec, event.dx, event.dy);
}

pub fn cursorSwipeEnd(listener: *wl.Listener(*wlr.Pointer.event.SwipeEnd), event: *wlr.Pointer.event.SwipeEnd) void {
    const input: *Input = @fieldParentPtr("cursor_swipe_end", listener);
    input.handleSwipeEnd(event.time_msec, event.cancelled);
}

pub fn cursorPinchBegin(listener: *wl.Listener(*wlr.Pointer.event.PinchBegin), event: *wlr.Pointer.event.PinchBegin) void {
    const input: *Input = @fieldParentPtr("cursor_pinch_begin", listener);
    input.handlePinchBegin(event.time_msec, event.fingers);
}

pub fn cursorPinchUpdate(listener: *wl.Listener(*wlr.Pointer.event.PinchUpdate), event: *wlr.Pointer.event.PinchUpdate) void {
    const input: *Input = @fieldParentPtr("cursor_pinch_update", listener);
    input.handlePinchUpdate(event.time_msec, event.dx, event.dy, event.scale, event.rotation);
}

pub fn cursorPinchEnd(listener: *wl.Listener(*wlr.Pointer.event.PinchEnd), event: *wlr.Pointer.event.PinchEnd) void {
    const input: *Input = @fieldParentPtr("cursor_pinch_end", listener);
    input.handlePinchEnd(event.time_msec, event.cancelled);
}

pub fn cursorHoldBegin(listener: *wl.Listener(*wlr.Pointer.event.HoldBegin), event: *wlr.Pointer.event.HoldBegin) void {
    const input: *Input = @fieldParentPtr("cursor_hold_begin", listener);
    input.handleHoldBegin(event.time_msec, event.fingers);
}

pub fn handleHoldBegin(input: *Input, time_msec: u32, fingers: u32) void {
    input.start_key = null;
    input.pointer_gestures.sendHoldBegin(input.seat, time_msec, fingers);
}

pub fn cursorHoldEnd(listener: *wl.Listener(*wlr.Pointer.event.HoldEnd), event: *wlr.Pointer.event.HoldEnd) void {
    const input: *Input = @fieldParentPtr("cursor_hold_end", listener);
    input.handleHoldEnd(event.time_msec, event.cancelled);
}

pub fn handleHoldEnd(input: *Input, time_msec: u32, canceled: bool) void {
    input.pointer_gestures.sendHoldEnd(input.seat, time_msec, canceled);
}

/// Camera changes cannot invalidate an in-flight client or compositor grab.
pub fn canZoom(input: *Input) bool {
    if (input.server.world.workspaces.mode != .canvas or input.server.world.overview.active() or input.server.world.panorama.output != null) return false;
    if (input.server.world.mini_map.dragging) return false;
    if (input.active_buttons != 0 or input.resize_session != null or input.seat.pointerHasGrab()) return false;
    if (input.server.world.pinching) return false;
    return input.cursor_mode == .passthrough or
        (input.cursor_mode == .pan and input.pan_session != null and input.pan_session.?.trigger == .super_key);
}

pub fn clientSurfaceHit(hit: scene_data.Hit) bool {
    return switch (hit) {
        .surface, .layer, .xwayland_unmanaged, .input_popup => true,
        else => false,
    };
}

pub fn compositorOwnsPinch(input: *Input) bool {
    if (!input.server.config.input.canvas_pinch_zoom) return false;
    if (input.server.world.workspaces.mode != .canvas or input.server.world.overview.active() or input.server.world.panorama.output != null) return false;
    if (input.server.locker != null or input.server.polkit_dialog != null or input.server.switcher.active()) return false;
    if (input.cursor_mode == .move or input.cursor_mode == .resize or input.resize_session != null) return false;
    return !clientSurfaceHit(scene_data.hitTest(input.server, input.cursor.x, input.cursor.y));
}

fn compositorOwnsSwipe(input: *Input, kind: zone_gesture.Kind) bool {
    if (input.server.world.workspaces.mode != .canvas or input.server.world.overview.active() or input.server.world.panorama.output != null) return false;
    if (input.server.locker != null or input.server.polkit_dialog != null or input.server.switcher.active()) return false;
    if (input.cursor_mode != .passthrough or input.resize_session != null) return false;
    if (kind == .three_finger_swipe) return true;
    return scene_data.hitTest(input.server, input.cursor.x, input.cursor.y) == .none;
}

fn canThreeFingerPan(input: *Input) bool {
    const server = input.server;
    if (!server.config.input.canvas_three_finger_pan or server.world.panorama.output != null or
        !input.directInputReachesClients() or input.tiling_grab != null or input.seat.pointerHasGrab() or
        input.pointer_constraints.active != null or input.shortcuts_inhibit.inhibiting()) return false;

    const output = Output.atLayout(server, input.cursor.x, input.cursor.y) orelse return false;
    return !output.hasFullscreenWindow();
}

/// A three-finger swipe moves the scrolling strip under the pointer,
/// whatever is under it, unless a client has taken the shortcuts.
pub fn stripSwipe(input: *Input, fingers: u32) ?u8 {
    if (fingers != 3 or !input.server.world.workspaces.active) return null;
    if (input.server.locker != null or input.server.polkit_dialog != null or input.server.switcher.active()) return null;
    if (input.shortcuts_inhibit.inhibiting()) return null;
    if (input.cursor_mode != .passthrough or input.resize_session != null or input.tiling_grab != null) return null;
    return scroll_motion.workspaceAt(input.server, input.cursor.x, input.cursor.y);
}

fn endStripSwipe(input: *Input, canceled: bool) void {
    const id = input.swipe_strip;
    input.gesture = .none;
    input.swipe_strip = 0;
    scroll_motion.end(input.server, id, canceled);
}

pub fn handlePinchBegin(input: *Input, time_msec: u32, fingers: u32) void {
    input.start_key = null;
    if (input.server.polkit_dialog != null or input.server.world.overview.active()) return;
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);
    if (input.gesture == .compositor_swipe) {
        if (input.zone_gesture != null) zone_gesture.end(input, false) else input.server.world.endPanGesture();
        input.gesture = .none;
        input.server.scheduleFrames();
    }
    if (input.gesture == .strip_swipe) endStripSwipe(input, false);
    if (fingers >= 2 and zone_gesture.begin(input, .pinch)) return;
    if (fingers >= 2 and compositorOwnsPinch(input)) {
        input.gesture = .compositor_pinch;
        input.server.world.beginPinch(input.cursor.x, input.cursor.y);
        return;
    }
    input.gesture = .client_pinch;
    input.pointer_gestures.sendPinchBegin(input.seat, time_msec, fingers);
}

pub fn handlePinchUpdate(input: *Input, time_msec: u32, dx: f64, dy: f64, scale: f64, rotation: f64) void {
    if (input.server.polkit_dialog != null or input.server.world.overview.active()) return;
    if (input.gesture == .compositor_pinch) {
        if (input.zone_gesture) |*gesture| gesture.pinch(input, scale) else input.server.world.pinchTo(scale);
        return;
    }
    input.pointer_gestures.sendPinchUpdate(input.seat, time_msec, dx, dy, scale, rotation);
}

pub fn handlePinchEnd(input: *Input, time_msec: u32, canceled: bool) void {
    if (input.gesture == .compositor_pinch) {
        if (input.zone_gesture != null) zone_gesture.end(input, canceled) else input.server.world.endPinch(canceled);
        input.gesture = .none;
        input.server.scheduleFrames();
        return;
    }
    if (input.gesture == .client_pinch) {
        input.pointer_gestures.sendPinchEnd(input.seat, time_msec, canceled);
    }
    input.gesture = .none;
}

pub fn handleSwipeBegin(input: *Input, time_msec: u32, fingers: u32) void {
    input.start_key = null;
    if (input.server.polkit_dialog != null or input.server.world.overview.active()) return;
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);
    if (input.gesture == .compositor_pinch) {
        if (input.zone_gesture != null) zone_gesture.end(input, false) else input.server.world.endPinch(false);
        input.gesture = .none;
    }
    if (input.gesture == .strip_swipe) endStripSwipe(input, false);
    if (stripSwipe(input, fingers)) |id| {
        input.gesture = .strip_swipe;
        input.swipe_strip = id;
        scroll_motion.begin(input.server, id, .swipe);
        return;
    }
    const canvas_gesture: ?zone_gesture.Kind = switch (fingers) {
        2 => .swipe,
        3 => if (canThreeFingerPan(input)) .three_finger_swipe else null,
        else => null,
    };
    if (canvas_gesture) |kind| {
        if (zone_gesture.begin(input, kind)) return;
        if (compositorOwnsSwipe(input, kind)) {
            input.gesture = .compositor_swipe;
            input.server.world.beginPan();
            return;
        }
    }
    input.gesture = .client_swipe;
    input.pointer_gestures.sendSwipeBegin(input.seat, time_msec, fingers);
}

pub fn handleSwipeUpdate(input: *Input, time_msec: u32, dx: f64, dy: f64) void {
    if (input.server.polkit_dialog != null or input.server.world.overview.active()) return;
    if (input.gesture == .compositor_swipe) {
        if (input.zone_gesture) |*gesture| return gesture.swipe(input, dx, dy);
        const zoom = input.server.world.camera.zoom();
        const pan_speed = input.server.config.input.pan_speed;
        input.server.world.panBy(-dx * pan_speed / zoom, -dy * pan_speed / zoom);
        return;
    }
    if (input.gesture == .strip_swipe) {
        const id = input.swipe_strip;
        scroll_motion.scrollBy(input.server, id, scroll_motion.along(input.server, id, dx, dy) * input.server.config.input.pan_speed);
        return;
    }
    if (input.gesture == .client_swipe) input.pointer_gestures.sendSwipeUpdate(input.seat, time_msec, dx, dy);
}

pub fn handleSwipeEnd(input: *Input, time_msec: u32, canceled: bool) void {
    if (input.gesture == .strip_swipe) return endStripSwipe(input, canceled);
    if (input.gesture == .compositor_swipe) {
        if (input.zone_gesture != null) zone_gesture.end(input, canceled) else if (canceled) input.server.world.cancelPan() else input.server.world.endPanGesture();
        input.gesture = .none;
        input.server.scheduleFrames();
        return;
    }
    if (input.gesture == .client_swipe) {
        input.pointer_gestures.sendSwipeEnd(input.seat, time_msec, canceled);
    }
    input.gesture = .none;
}
