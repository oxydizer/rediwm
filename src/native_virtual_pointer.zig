//! wlr-virtual-pointer-v1: the pointer of remote control and automation. As in
//! Classic it shares the cursor with the mouse and never reaches the lock
//! screen. Who may bind it is `global_filter.zig`'s decision.
//!
//! The seat only counts buttons. So that no source releases another one's, a
//! virtual pointer presses only while nobody holds any, and then those down are
//! all its own. Whoever sits at the machine goes first: a real press takes them
//! away. What the seat forgets (a lock, another console) is forgotten here.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Head = c.struct_output_head;
const Seat = c.struct_seat;
const Server = c.struct_server;
const step = 120;
/// BTN_MOUSE and the rest of its row.
const first_button = 0x110;
const last_button = 0x11f;

/// Collected until the frame. No value: scrolling ends.
const Axis = struct { value: c.wl_fixed_t = 0, steps: i32 = 0 };

const Pointer = struct {
    link: c.struct_wl_list = .{},
    seat: *Seat,
    /// Made for this display, and useless without it.
    head: ?*const Head = null,
    /// Its display went away, or it was made for something that had. It does
    /// not turn to another one: the client would click somewhere else.
    lost: bool = false,
    down: std.StaticBitSet(last_button - first_button + 1) = .empty,
    axes: [2]?Axis = .{ null, null },
    source: u32 = c.WL_POINTER_AXIS_SOURCE_WHEEL,

    fn of(resource: Resource) *Pointer {
        return wl.owner(Pointer, resource).?;
    }

    /// Whether it may do anything now. Never on the lock screen, on another
    /// console or without displays, nor into what somebody else holds.
    fn admitted(self: *const Pointer) bool {
        const seat = self.seat;
        const server: *const Server = seat.server;
        if (self.lost or !seat.active or !seat.inside or seat.capabilities & c.WL_SEAT_CAPABILITY_POINTER == 0 or
            server.locker != null or server.capture_suspended or server.failed != 0 or server.head_count == 0) return false;
        return pointers.holder == self or (seat.buttons == 0 and seat.grab.target == null and seat.transfer == null and !c.touch_active(&seat.touch));
    }

    /// Before anything it does. Kinetic scrolling belongs to fingers.
    fn begins(self: *const Pointer) bool {
        if (!self.admitted()) return false;
        const server: *Server = self.seat.server;
        if (server.cancel_kinetic_scroll) |cancel| cancel(server.direct_input_owner);
        return true;
    }

    fn move(self: *Pointer, x: f64, y: f64) void {
        const server: *Server = self.seat.server;
        var to_x = x;
        var to_y = y;
        c.output_clamp(server, &to_x, &to_y);
        c.seat_motion(self.seat, null, c.frame_time_ms(), c.wl_fixed_from_double(to_x), c.wl_fixed_from_double(to_y));
        // Only a cursor of our own has to be drawn at its new place.
        if (self.seat.cursor.local) @import("native_repaint_origin.zig").emit(server, .direct_input_pointer);
    }

    fn press(self: *Pointer, code: u32, pressed: bool) void {
        pointers.dispatching = true;
        defer pointers.dispatching = false;
        if (pressed) {
            pointers.holder = self;
            self.down.set(code - first_button);
        } else {
            self.down.unset(code - first_button);
            if (self.down.count() == 0) pointers.holder = null;
        }
        c.seat_button(self.seat, null, 0, c.frame_time_ms(), code, @intFromBool(pressed));
    }

    fn forget(self: *Pointer) void {
        self.down = .empty;
        self.axes = .{ null, null };
        self.source = c.WL_POINTER_AXIS_SOURCE_WHEEL;
        if (pointers.holder == self) pointers.holder = null;
    }
};

// There is one server in a process.
var pointers: struct {
    all: c.struct_wl_list = .{},
    /// The one whose buttons are down.
    holder: ?*Pointer = null,
    dispatching: bool = false,
} = .{};

/// The seat starts over. Its count of buttons is zero right after this, also
/// for a grab at a window's rim, which waits for a real button's release.
fn seatReset(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    if (pointers.holder != null) seat.band_buttons = false;
    var all = wl.Iterator(Pointer, "link").init(&pointers.all);
    while (all.next()) |pointer| pointer.forget();
}

/// A button that goes to the seat. False: a release whose press was forgotten,
/// while the buttons that are down are not its own.
fn otherButton(raw: [*c]Seat, pressed: bool) callconv(.c) bool {
    const seat: *Seat = raw;
    // Scrolling that waits for its frame was meant for before this.
    if (pressed) {
        var all = wl.Iterator(Pointer, "link").init(&pointers.all);
        while (all.next()) |pointer| if (!pointers.dispatching or pointer != pointers.holder) {
            pointer.axes = .{ null, null };
        };
    }
    const holder = pointers.holder orelse return true;
    if (pointers.dispatching) return true;
    if (!pressed) return false;
    holder.forget();
    c.seat_cancel_buttons(seat);
    // What is under the pointer gets the real press.
    if (seat.server.*.sync_focus) |sync| sync(seat);
    return true;
}

fn outputGone(head: [*c]Head) callconv(.c) void {
    var all = wl.Iterator(Pointer, "link").init(&pointers.all);
    while (all.next()) |pointer| if (pointer.head == @as(?*const Head, head)) {
        // Buttons stay down until the client releases them or goes.
        pointer.head = null;
        pointer.lost = true;
        pointer.axes = .{ null, null };
    };
}

fn motion(_: Client, resource: Resource, _: u32, dx: c.wl_fixed_t, dy: c.wl_fixed_t) callconv(.c) void {
    const self = Pointer.of(resource);
    if (!self.begins()) return;
    const seat = self.seat;
    const raw_x = c.wl_fixed_to_double(dx);
    const raw_y = c.wl_fixed_to_double(dy);
    // The user's acceleration counts, as in Classic.
    const host = seat.server.*.desktop_input;
    const factor = if (host != null and host.*.pointer_multiplier != null) host.*.pointer_multiplier.?(host.*.context, raw_x, raw_y) else 1;
    const x = raw_x * factor;
    const y = raw_y * factor;
    // Games follow this one; the cursor may be held in place.
    c.pointer_relative(seat, @as(u64, c.frame_time_ms()) * 1000, x, y, raw_x, raw_y);
    self.move(c.wl_fixed_to_double(seat.x) + x, c.wl_fixed_to_double(seat.y) + y);
}

fn motionAbsolute(_: Client, resource: Resource, _: u32, x: u32, y: u32, width: u32, height: u32) callconv(.c) void {
    const self = Pointer.of(resource);
    if (width == 0 or height == 0 or !self.begins()) return;
    // A display's box already has its scale and rotation. Without a display,
    // positions span all of them.
    const box = if (self.head) |head| head.box else self.seat.server.*.logical;
    self.move(along(box.x, box.width, x, width), along(box.y, box.height, y, height));
}

/// The far edge still belongs to the box, not to the display beside it.
fn along(start: i32, length: i32, at: u32, extent: u32) f64 {
    const part = @as(f64, @floatFromInt(@min(at, extent))) / @as(f64, @floatFromInt(extent));
    const size: f64 = @floatFromInt(length);
    return @as(f64, @floatFromInt(start)) + @min(part * size, size - 1.0 / 256.0);
}

fn button(_: Client, resource: Resource, _: u32, code: u32, state: u32) callconv(.c) void {
    const self = Pointer.of(resource);
    if (code < first_button or code > last_button) return;
    const held = self.down.isSet(code - first_button);
    switch (state) {
        c.WL_POINTER_BUTTON_STATE_PRESSED => if (!held and self.begins()) self.press(code, true),
        // Its own only. One that was refused or taken away is not down.
        c.WL_POINTER_BUTTON_STATE_RELEASED => if (held) self.press(code, false),
        else => {},
    }
}

fn setAxis(resource: Resource, id: u32, value: Axis) void {
    if (id > c.WL_POINTER_AXIS_HORIZONTAL_SCROLL)
        return c.wl_resource_post_error(resource, c.ZWLR_VIRTUAL_POINTER_V1_ERROR_INVALID_AXIS, "invalid axis");
    const self = Pointer.of(resource);
    if (self.admitted()) self.axes[id] = value;
}

fn axis(_: Client, resource: Resource, _: u32, id: u32, value: c.wl_fixed_t) callconv(.c) void {
    setAxis(resource, id, .{ .value = value });
}

fn axisStop(_: Client, resource: Resource, _: u32, id: u32) callconv(.c) void {
    setAxis(resource, id, .{});
}

fn axisDiscrete(_: Client, resource: Resource, _: u32, id: u32, value: c.wl_fixed_t, steps: i32) callconv(.c) void {
    setAxis(resource, id, .{ .value = value, .steps = if (value == 0) 0 else steps });
}

fn axisSource(_: Client, resource: Resource, source: u32) callconv(.c) void {
    if (source > c.WL_POINTER_AXIS_SOURCE_WHEEL_TILT)
        return c.wl_resource_post_error(resource, c.ZWLR_VIRTUAL_POINTER_V1_ERROR_INVALID_AXIS_SOURCE, "invalid axis source");
    Pointer.of(resource).source = source;
}

fn frame(_: Client, resource: Resource) callconv(.c) void {
    const self = Pointer.of(resource);
    const axes = self.axes;
    const source = self.source;
    self.axes = .{ null, null };
    self.source = c.WL_POINTER_AXIS_SOURCE_WHEEL;
    if ((axes[0] == null and axes[1] == null) or !self.begins()) return;
    const seat = self.seat;
    const handlers = &c.seat_pointer_events;
    const time = c.frame_time_ms();
    handlers.axis_source.?(seat, null, source);
    for (axes, 0..) |pending, index| {
        const event = pending orelse continue;
        const id: u32 = @intCast(index);
        if (event.steps != 0) handlers.axis_value120.?(seat, null, id, event.steps *| step);
        if (event.value != 0)
            handlers.axis.?(seat, null, time, id, event.value)
        else
            handlers.axis_stop.?(seat, null, time, id);
    }
    handlers.frame.?(seat, null);
}

const pointer_requests: c.struct_zwlr_virtual_pointer_v1_interface = .{
    .motion = motion,
    .motion_absolute = motionAbsolute,
    .button = button,
    .axis = axis,
    .frame = frame,
    .axis_source = axisSource,
    .axis_stop = axisStop,
    .axis_discrete = axisDiscrete,
    .destroy = wl.destroy_request,
};

/// The seat has a pointer while there is a virtual one, mouse or not.
fn counted(server: *Server, delta: i32) void {
    server.virtual_pointers += delta;
    if (server.pointers_changed) |changed| changed(server.direct_input_owner);
}

/// A client that goes away leaves no button down.
fn gone(resource: Resource) callconv(.c) void {
    const self = Pointer.of(resource);
    while (self.down.findFirstSet()) |index| self.press(first_button + @as(u32, @intCast(index)), false);
    c.wl_list_remove(&self.link);
    counted(self.seat.server, -1);
    alloc.destroy(self);
}

/// No seat or display given: the only seat, and all displays. One that is not
/// there any more gives a pointer that does nothing.
fn createOn(client: Client, manager: Resource, seat_object: Resource, output: Resource, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?;
    const self = alloc.create(Pointer) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .seat = seat };
    if (output != null) self.head = wl.owner(Head, output);
    self.lost = (output != null and self.head == null) or (seat_object != null and wl.owner(Seat, seat_object) != seat);
    if (wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwlr_virtual_pointer_v1_interface, &pointer_requests, self, gone) == null)
        return alloc.destroy(self);
    c.wl_list_insert(&pointers.all, &self.link);
    counted(seat.server, 1);
}

fn create(client: Client, manager: Resource, seat: Resource, id: u32) callconv(.c) void {
    createOn(client, manager, seat, null, id);
}

const manager_requests: c.struct_zwlr_virtual_pointer_manager_v1_interface = .{
    .create_virtual_pointer = create,
    .destroy = wl.destroy_request,
    .create_virtual_pointer_with_output = createOn,
};

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.zwlr_virtual_pointer_manager_v1_interface, &manager_requests, data, null);
}

pub export fn virtual_pointer_init(seat: *Seat) bool {
    c.wl_list_init(&pointers.all);
    const server: *Server = seat.server;
    server.other_button = otherButton;
    server.forget_virtual_buttons = seatReset;
    server.virtual_output_gone = outputGone;
    return c.wl_global_create(server.display, &c.zwlr_virtual_pointer_manager_v1_interface, 2, seat, bind) != null;
}
