// Each wl_touch owns only contacts it observed from down. Motion keeps
// targeting that original surface, even outside its bounds.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Touch = c.struct_touch;
const Surface = c.struct_surface;
const Parent = ?*c.struct_wl_touch;
const Data = ?*anyopaque;
const Devices = wl.Iterator(Device, "link");
const Points = wl.Iterator(Point, "link");
const primary_button = 0x110;

const Point = struct {
    link: c.struct_wl_list = .{},
    device: *Device,
    surface: *Surface,
    listener: c.struct_wl_listener = .{ .notify = destroyed },
    id: i32,

    fn drop(self: *Point) void {
        c.wl_list_remove(&self.link);
        c.wl_list_remove(&self.listener.link);
        alloc.destroy(self);
    }

    fn destroyed(listener: [*c]c.struct_wl_listener, _: Data) callconv(.c) void {
        const ptr: *c.struct_wl_listener = listener;
        const point: *Point = @fieldParentPtr("listener", ptr);
        point.device.clear(true);
    }
};

const Device = struct {
    link: c.struct_wl_list = .{},
    points: c.struct_wl_list = .{},
    resource: wl.Resource = null,
    pending: bool = false,

    fn find(self: *Device, id: i32) ?*Point {
        var points = Points.init(&self.points);
        while (points.next()) |point| {
            if (point.id == id) return point;
        }
        return null;
    }

    fn clear(self: *Device, notify: bool) void {
        if (notify and c.wl_list_empty(&self.points) == 0) c.wl_touch_send_cancel(self.resource);
        var points = Points.init(&self.points);
        while (points.next()) |point| point.drop();
        self.pending = false;
    }

    fn gone(resource: wl.Resource) callconv(.c) void {
        const device = wl.owner(Device, resource).?;
        device.clear(false);
        c.wl_list_remove(&device.link);
        alloc.destroy(device);
    }

    fn owns(self: *Device, surface: *Surface) bool {
        return c.wl_resource_get_client(self.resource) == c.wl_resource_get_client(surface.base);
    }
};

// Only contacts actually delivered to a child, or an emulated pointer
// contact, hold interaction authority. Released/cancelled points are dropped
// immediately, so the keyboard switcher can open after the final contact.
pub export fn touch_active(touch: *Touch) bool {
    if (touch.emulating) return true;
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        if (c.wl_list_empty(&device.points) == 0) return true;
    }
    return false;
}

pub export fn touch_sync(touch: *Touch) void {
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        var points = Points.init(&device.points);
        while (points.next()) |point| {
            if (point.surface.root != null) continue;
            device.clear(true);
            break;
        }
    }
}

// A single contact can emulate a primary click for shell controls and
// clients without touch. Restore the physical pointer on interruption.
fn emulate(touch: *Touch, time: u32, id: i32, x: i32, y: i32) void {
    const seat: *c.struct_seat = touch.server.*.seat;
    if (touch.emulating or seat.buttons != 0) return;
    touch.emulating = true;
    touch.pointer_id = id;
    touch.time = time;
    touch.pointer_inside = seat.inside;
    touch.pointer_x = seat.x;
    touch.pointer_y = seat.y;
    seat.inside = true;
    seat.cursor.inside = false;
    c.seat_motion(seat, null, time, x, y);
    c.seat_button(seat, null, 0, time, primary_button, c.WL_POINTER_BUTTON_STATE_PRESSED);
}

fn release(touch: *Touch, time: u32) void {
    touch.emulating = false;
    if (touch.server.*.publish == null) return;
    const seat: *c.struct_seat = touch.server.*.seat;
    c.seat_button(seat, null, 0, time, primary_button, c.WL_POINTER_BUTTON_STATE_RELEASED);
    seat.inside = touch.pointer_inside;
    seat.cursor.inside = touch.pointer_inside;
    c.seat_motion(seat, null, time, touch.pointer_x, touch.pointer_y);
}

pub export fn touch_interrupt(touch: *Touch) void {
    if (!touch.emulating) return;
    if (touch.server.*.publish != null) {
        _ = c.desktop_panel_motion(touch.server, 0, 0, false);
        c.desktop_motion(touch.server, 0, 0, false);
    }
    release(touch, touch.time);
}

fn accepts(touch: *Touch, target: *Surface) bool {
    const host = touch.server.*.desktop_input;
    if (host != null and host.*.menu_open.?(host.*.context)) return false;
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        if (device.owns(target)) return true;
    }
    return false;
}

fn fromData(data: Data) *Touch {
    return @ptrCast(@alignCast(data.?));
}

fn down(data: Data, _: Parent, _: u32, time: u32, _: ?*c.struct_wl_surface, id: i32, x: i32, y: i32) callconv(.c) void {
    const touch = fromData(data);
    const server: *c.struct_server = touch.server;
    server.seat.*.start_tap = 0;
    c.idle_activity(server.seat);
    c.desktop_peek_end(server);
    // An unsupported touch opener must not click through a just-retired
    // XDG window menu or switcher. Ordinary taskbar touch behavior is unchanged.
    if (server.seat.*.switcher.count != 0 or server.seat.*.switcher_pointer_grab or server.seat.*.xdg_menu_target != 0 or server.seat.*.xdg_menu_opener_grab) {
        _ = c.seat_touch_focus(server.seat, null);
        return;
    }
    var sx: i32 = undefined;
    var sy: i32 = undefined;
    const target = c.surface_at(server, x, y, &sx, &sy);
    if (target == null or !accepts(touch, target)) return emulate(touch, time, id, x, y);
    if (!c.seat_touch_focus(server.seat, target)) return;
    const serial = c.wl_display_next_serial(server.display);
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        if (!device.owns(target)) continue;
        const point = alloc.create(Point) catch return c.wl_resource_post_no_memory(device.resource);
        point.* = .{ .device = device, .surface = target, .id = id };
        c.wl_resource_add_destroy_listener(target.*.base, &point.listener);
        c.wl_list_insert(&device.points, &point.link);
        c.remember_input(server.seat, device.resource, serial);
        c.wl_touch_send_down(device.resource, serial, time, target.*.base, id, sx, sy);
        device.pending = true;
    }
}

fn motion(data: Data, _: Parent, time: u32, id: i32, x: i32, y: i32) callconv(.c) void {
    const touch = fromData(data);
    c.idle_activity(touch.server.*.seat);
    if (touch.emulating and touch.pointer_id == id) {
        touch.time = time;
        return c.seat_motion(touch.server.*.seat, null, time, x, y);
    }
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        const point = device.find(id) orelse continue;
        var sx: i32 = undefined;
        var sy: i32 = undefined;
        if (!c.surface_local(point.surface, x, y, true, &sx, &sy)) {
            device.clear(true);
            continue;
        }
        c.wl_touch_send_motion(device.resource, time, id, sx, sy);
        device.pending = true;
    }
}

fn up(data: Data, _: Parent, _: u32, time: u32, id: i32) callconv(.c) void {
    const touch = fromData(data);
    const server: *c.struct_server = touch.server;
    c.idle_activity(server.seat);
    if (touch.emulating and touch.pointer_id == id) return release(touch, time);
    const serial = c.wl_display_next_serial(server.display);
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| {
        const point = device.find(id) orelse continue;
        c.remember_input(server.seat, device.resource, serial);
        c.wl_touch_send_up(device.resource, serial, time, id);
        device.pending = true;
        point.drop();
    }
}

fn frame(data: Data, _: Parent) callconv(.c) void {
    var devices = Devices.init(&fromData(data).devices);
    while (devices.next()) |device| {
        if (device.pending) c.wl_touch_send_frame(device.resource);
        device.pending = false;
    }
}

fn cancel(data: Data, _: Parent) callconv(.c) void {
    const touch = fromData(data);
    touch_interrupt(touch);
    var devices = Devices.init(&touch.devices);
    while (devices.next()) |device| device.clear(true);
}

fn shape(data: Data, _: Parent, id: i32, major: i32, minor: i32) callconv(.c) void {
    var devices = Devices.init(&fromData(data).devices);
    while (devices.next()) |device| {
        if (c.wl_resource_get_version(device.resource) < c.WL_TOUCH_SHAPE_SINCE_VERSION or device.find(id) == null) continue;
        c.wl_touch_send_shape(device.resource, id, major, minor);
        device.pending = true;
    }
}

fn orientation(data: Data, _: Parent, id: i32, angle: i32) callconv(.c) void {
    var devices = Devices.init(&fromData(data).devices);
    while (devices.next()) |device| {
        if (c.wl_resource_get_version(device.resource) < c.WL_TOUCH_ORIENTATION_SINCE_VERSION or device.find(id) == null) continue;
        c.wl_touch_send_orientation(device.resource, id, angle);
        device.pending = true;
    }
}

pub export const seat_touch_events: c.struct_wl_touch_listener = .{
    .down = down,
    .up = up,
    .motion = motion,
    .frame = frame,
    .cancel = cancel,
    .shape = shape,
    .orientation = orientation,
};

pub export fn touch_capability(touch: *Touch, parent: ?*c.struct_wl_seat, present: bool) void {
    if (present and touch.parent == null) {
        touch.parent = c.wl_seat_get_touch(parent);
        if (touch.parent != null) _ = c.wl_touch_add_listener(touch.parent, &seat_touch_events, touch);
    } else if (!present and touch.parent != null) {
        cancel(touch, touch.parent);
        if (c.wl_touch_get_version(touch.parent) >= c.WL_TOUCH_RELEASE_SINCE_VERSION)
            c.wl_touch_release(touch.parent)
        else
            c.wl_touch_destroy(touch.parent);
        touch.parent = null;
    }
}

const requests: c.struct_wl_touch_interface = .{ .release = wl.destroy_request };
pub export fn touch_bind(touch: *Touch, client: wl.Client, binding: wl.Resource, id: u32) void {
    const device = alloc.create(Device) catch return c.wl_client_post_no_memory(client);
    device.* = .{};
    device.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(binding)), &c.wl_touch_interface, &requests, device, Device.gone);
    if (device.resource == null) return alloc.destroy(device);
    c.wl_list_init(&device.points);
    c.wl_list_insert(&touch.devices, &device.link);
}
