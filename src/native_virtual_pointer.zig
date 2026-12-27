//! wlr-virtual-pointer-v1: the pointer of remote control and automation, such
//! as wayvnc or KDE Connect. As in Classic it shares the cursor with the mouse
//! and never reaches the lock screen. Who may bind it is `global_filter.zig`'s
//! decision.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Head = c.struct_output_head;
const Seat = c.struct_seat;
const step = 120;

const Axis = struct { time: u32 = 0, value: c.wl_fixed_t = 0, steps: i32 = 0 };

const Pointer = struct {
    seat: *Seat,
    /// What absolute positions refer to; without it, all displays.
    head: ?*const Head = null,
    identity: u32 = 0,
    /// A client that goes away leaves no button down.
    buttons: [16]u32 = undefined,
    down: usize = 0,
    axes: [2]?Axis = .{ null, null },
    source: u32 = c.WL_POINTER_AXIS_SOURCE_WHEEL,

    fn of(resource: Resource) *Pointer {
        return wl.owner(Pointer, resource).?;
    }

    /// Not while locked, nor while another console has the hardware.
    fn live(self: *const Pointer) bool {
        return self.seat.server.*.locker == null and self.seat.capabilities & c.WL_SEAT_CAPABILITY_POINTER != 0;
    }

    fn area(self: *const Pointer) c.struct_rediwm_snap {
        const server = self.seat.server;
        for (server.*.heads[0..server.*.head_count]) |*head| {
            if (head == self.head and head.mode.identity == self.identity) return head.box;
        }
        return server.*.logical;
    }

    fn move(self: *Pointer, time: u32, x: f64, y: f64) void {
        const server = self.seat.server;
        var to_x = x;
        var to_y = y;
        c.output_clamp(server, &to_x, &to_y);
        c.seat_motion(self.seat, null, time, c.wl_fixed_from_double(to_x), c.wl_fixed_from_double(to_y));
        // Only a cursor of our own has to be drawn at its new place.
        if (self.seat.cursor.local) @import("native_repaint_origin.zig").emit(server, .direct_input_pointer);
    }

    /// False for a release without its press, and a press that is down already.
    fn count(self: *Pointer, code: u32, pressed: bool) bool {
        const known = std.mem.findScalar(u32, self.buttons[0..self.down], code);
        if (pressed) {
            if (known != null or self.down == self.buttons.len) return false;
            self.buttons[self.down] = code;
            self.down += 1;
        } else {
            const index = known orelse return false;
            self.down -= 1;
            self.buttons[index] = self.buttons[self.down];
        }
        return true;
    }
};

fn motion(_: Client, resource: Resource, time: u32, dx: c.wl_fixed_t, dy: c.wl_fixed_t) callconv(.c) void {
    const self = Pointer.of(resource);
    if (!self.live()) return;
    const x = c.wl_fixed_to_double(dx);
    const y = c.wl_fixed_to_double(dy);
    // Games follow this one; the cursor may be held in place.
    c.pointer_relative(self.seat, @as(u64, time) * 1000, x, y, x, y);
    self.move(time, c.wl_fixed_to_double(self.seat.x) + x, c.wl_fixed_to_double(self.seat.y) + y);
}

fn motionAbsolute(_: Client, resource: Resource, time: u32, x: u32, y: u32, width: u32, height: u32) callconv(.c) void {
    const self = Pointer.of(resource);
    if (!self.live() or width == 0 or height == 0) return;
    const box = self.area();
    self.move(time, along(box.x, box.width, x, width), along(box.y, box.height, y, height));
}

fn along(start: i32, length: i32, at: u32, extent: u32) f64 {
    const part = @as(f64, @floatFromInt(@min(at, extent))) / @as(f64, @floatFromInt(extent));
    return @as(f64, @floatFromInt(start)) + part * @as(f64, @floatFromInt(length));
}

fn button(_: Client, resource: Resource, time: u32, code: u32, state: u32) callconv(.c) void {
    const self = Pointer.of(resource);
    const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
    // A press that was not delivered must not be released later either.
    if (pressed and !self.live()) return;
    if (self.count(code, pressed) and self.live()) c.seat_button(self.seat, null, 0, time, code, @intFromBool(pressed));
}

/// Scrolling is collected until the frame, as in wlroots.
fn setAxis(resource: Resource, id: u32, value: Axis) void {
    if (id > c.WL_POINTER_AXIS_HORIZONTAL_SCROLL)
        return c.wl_resource_post_error(resource, c.ZWLR_VIRTUAL_POINTER_V1_ERROR_INVALID_AXIS, "invalid axis");
    Pointer.of(resource).axes[id] = value;
}

fn axis(_: Client, resource: Resource, time: u32, id: u32, value: c.wl_fixed_t) callconv(.c) void {
    setAxis(resource, id, .{ .time = time, .value = value });
}

fn axisStop(_: Client, resource: Resource, time: u32, id: u32) callconv(.c) void {
    setAxis(resource, id, .{ .time = time });
}

fn axisDiscrete(_: Client, resource: Resource, time: u32, id: u32, value: c.wl_fixed_t, steps: i32) callconv(.c) void {
    setAxis(resource, id, .{ .time = time, .value = value, .steps = steps });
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
    if ((axes[0] == null and axes[1] == null) or !self.live()) return;
    const handlers = &c.seat_pointer_events;
    handlers.axis_source.?(self.seat, null, source);
    for (axes, 0..) |pending, index| {
        const event = pending orelse continue;
        const id: u32 = @intCast(index);
        if (event.steps != 0) handlers.axis_value120.?(self.seat, null, id, event.steps *| step);
        if (event.value != 0)
            handlers.axis.?(self.seat, null, event.time, id, event.value)
        else
            handlers.axis_stop.?(self.seat, null, event.time, id);
    }
    handlers.frame.?(self.seat, null);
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
fn counted(server: *c.struct_server, delta: i32) void {
    server.virtual_pointers += delta;
    if (server.pointers_changed) |changed| changed(server.direct_input_owner);
}

fn gone(resource: Resource) callconv(.c) void {
    const self = Pointer.of(resource);
    if (self.live()) for (self.buttons[0..self.down]) |code| c.seat_button(self.seat, null, 0, c.frame_time_ms(), code, 0);
    counted(self.seat.server, -1);
    alloc.destroy(self);
}

fn createOn(client: Client, manager: Resource, _: Resource, output: Resource, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?;
    const self = alloc.create(Pointer) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .seat = seat };
    if (output != null) if (wl.owner(Head, output)) |head| {
        self.head = head;
        self.identity = head.mode.identity;
    };
    if (wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.zwlr_virtual_pointer_v1_interface, &pointer_requests, self, gone) == null)
        return alloc.destroy(self);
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
    return c.wl_global_create(seat.server.*.display, &c.zwlr_virtual_pointer_manager_v1_interface, 2, seat, bind) != null;
}
