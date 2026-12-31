//! zwp_pointer_gestures_v1: touchpad swipes, pinches and holds go to the
//! window under the pointer, unless the shell took one when it began
//! (`native_direct_input.zig` decides between window and desktop navigation).
//!
//! Only an object that was sent a begin gets the updates and the end. When the
//! pointer leaves the window, or the shell takes the pointer for a move or a
//! drag, the gesture is cancelled there and the rest of it goes nowhere.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = @import("std").heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Fixed = c.wl_fixed_t;
const Kind = c.enum_seat_gesture;

const Receiver = struct {
    link: c.struct_wl_list = .{},
    resource: Resource = null,
    kind: Kind,
    begun: bool = false,
    /// The window it began in, only ever compared, and whether the session was
    /// locked then.
    window: ?*Surface = null,
    locked: bool = false,

    fn end(self: *Receiver, serial: u32, time: u32, cancelled: bool) void {
        self.begun = false;
        const flag = @intFromBool(cancelled);
        switch (self.kind) {
            c.GESTURE_SWIPE => c.zwp_pointer_gesture_swipe_v1_send_end(self.resource, serial, time, flag),
            c.GESTURE_PINCH => c.zwp_pointer_gesture_pinch_v1_send_end(self.resource, serial, time, flag),
            else => c.zwp_pointer_gesture_hold_v1_send_end(self.resource, serial, time, flag),
        }
    }

    fn gone(resource: Resource) callconv(.c) void {
        const self = wl.owner(Receiver, resource).?;
        c.wl_list_remove(&self.link);
        alloc.destroy(self);
    }
};
const Receivers = wl.Iterator(Receiver, "link");

fn finish(seat: *Seat, time: u32, cancelled: bool) void {
    var serial: ?u32 = null;
    var receivers = Receivers.init(&seat.gestures);
    while (receivers.next()) |receiver| if (receiver.begun) {
        if (serial == null) serial = c.wl_display_next_serial(seat.server.*.display);
        receiver.end(serial.?, time, cancelled);
    };
}

fn taken(seat: *const Seat) bool {
    return seat.transfer != null or seat.grab.target != null;
}

fn root(surface: ?*Surface) ?*Surface {
    return if (surface) |s| s.root else null;
}

fn locked(seat: *const Seat) bool {
    return seat.server.*.locker != null;
}

/// Ends a gesture that began on the other side of the lock screen, even for
/// one client that has windows on both. False if that ended it.
fn sameSession(seat: *Seat, receiver: *const Receiver, time: u32) bool {
    if (receiver.locked == locked(seat)) return true;
    finish(seat, time, true);
    return false;
}

/// The pointer is about to enter `target`.
pub export fn gestures_leave(seat: *Seat, target: ?*Surface) void {
    var receivers = Receivers.init(&seat.gestures);
    while (receivers.next()) |receiver| if (receiver.begun) {
        if (!sameSession(seat, receiver, c.frame_time_ms())) return;
        // Not another window of the same client either.
        if (!wl.owns(receiver.resource, target) or receiver.window != root(target)) return finish(seat, c.frame_time_ms(), true);
    };
}

pub export fn gesture_begin(seat: *Seat, kind: Kind, time: u32, fingers: u32) void {
    finish(seat, time, true);
    if (!seat.inside or seat.hover == null or taken(seat)) return;
    const serial = c.wl_display_next_serial(seat.server.*.display);
    const surface = seat.hover.*.base;
    var receivers = Receivers.init(&seat.gestures);
    while (receivers.next()) |receiver| {
        if (receiver.kind != kind or !wl.owns(receiver.resource, seat.hover)) continue;
        receiver.begun = true;
        receiver.window = root(seat.hover);
        receiver.locked = locked(seat);
        switch (kind) {
            c.GESTURE_SWIPE => c.zwp_pointer_gesture_swipe_v1_send_begin(receiver.resource, serial, time, surface, fingers),
            c.GESTURE_PINCH => c.zwp_pointer_gesture_pinch_v1_send_begin(receiver.resource, serial, time, surface, fingers),
            else => c.zwp_pointer_gesture_hold_v1_send_begin(receiver.resource, serial, time, surface, fingers),
        }
    }
}

/// A hold has no updates. Scale and rotation are a pinch's.
pub export fn gesture_update(seat: *Seat, time: u32, dx: Fixed, dy: Fixed, scale: Fixed, rotation: Fixed) void {
    if (taken(seat)) return finish(seat, time, true);
    var receivers = Receivers.init(&seat.gestures);
    while (receivers.next()) |receiver| if (receiver.begun) {
        if (!sameSession(seat, receiver, time)) return;
        switch (receiver.kind) {
            c.GESTURE_SWIPE => c.zwp_pointer_gesture_swipe_v1_send_update(receiver.resource, time, dx, dy),
            c.GESTURE_PINCH => c.zwp_pointer_gesture_pinch_v1_send_update(receiver.resource, time, dx, dy, scale, rotation),
            else => {},
        }
    };
}

pub export fn gesture_end(seat: *Seat, time: u32, cancelled: bool) void {
    var receivers = Receivers.init(&seat.gestures);
    while (receivers.next()) |receiver| if (receiver.begun and !sameSession(seat, receiver, time)) return;
    finish(seat, time, cancelled or taken(seat));
}

const swipe_requests: c.struct_zwp_pointer_gesture_swipe_v1_interface = .{ .destroy = wl.destroy_request };
const pinch_requests: c.struct_zwp_pointer_gesture_pinch_v1_interface = .{ .destroy = wl.destroy_request };
const hold_requests: c.struct_zwp_pointer_gesture_hold_v1_interface = .{ .destroy = wl.destroy_request };

fn add(client: Client, manager: Resource, id: u32, pointer: Resource, kind: Kind) void {
    const seat = wl.owner(Seat, pointer).?;
    const self = alloc.create(Receiver) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .kind = kind };
    const version: u32 = @intCast(c.wl_resource_get_version(manager));
    self.resource = switch (kind) {
        c.GESTURE_SWIPE => wl.create_version(client, id, version, &c.zwp_pointer_gesture_swipe_v1_interface, &swipe_requests, self, Receiver.gone),
        c.GESTURE_PINCH => wl.create_version(client, id, version, &c.zwp_pointer_gesture_pinch_v1_interface, &pinch_requests, self, Receiver.gone),
        else => wl.create_version(client, id, version, &c.zwp_pointer_gesture_hold_v1_interface, &hold_requests, self, Receiver.gone),
    };
    if (self.resource == null) return alloc.destroy(self);
    c.wl_list_insert(&seat.gestures, &self.link);
}

fn getSwipe(client: Client, manager: Resource, id: u32, pointer: Resource) callconv(.c) void {
    add(client, manager, id, pointer, c.GESTURE_SWIPE);
}
fn getPinch(client: Client, manager: Resource, id: u32, pointer: Resource) callconv(.c) void {
    add(client, manager, id, pointer, c.GESTURE_PINCH);
}
fn getHold(client: Client, manager: Resource, id: u32, pointer: Resource) callconv(.c) void {
    add(client, manager, id, pointer, c.GESTURE_HOLD);
}

const manager_requests: c.struct_zwp_pointer_gestures_v1_interface = .{
    .get_swipe_gesture = getSwipe,
    .get_pinch_gesture = getPinch,
    .release = wl.destroy_request,
    .get_hold_gesture = getHold,
};

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.zwp_pointer_gestures_v1_interface, &manager_requests, data, null);
}

/// Only for a managed seat: a parent compositor's gestures are not relayed.
pub export fn gestures_init(seat: *Seat) bool {
    return c.wl_global_create(seat.server.*.display, &c.zwp_pointer_gestures_v1_interface, 3, seat, bind) != null;
}
