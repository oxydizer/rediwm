// Direct libinput and nested Wayland share this listener. Only the
// hovered client's pointers may receive a scroll or its metadata.
const c = @import("native_scene");
const Seat = c.struct_seat;
const Pointer = ?*c.struct_wl_pointer;
const Data = ?*anyopaque;
const step = 120;

pub export const seat_pointer_events: c.struct_wl_pointer_listener = .{
    .enter = c.seat_enter,
    .leave = c.seat_leave,
    .motion = c.seat_motion,
    .button = c.seat_button,
    .axis = axis,
    .frame = frame,
    .axis_source = source,
    .axis_stop = stop,
    .axis_discrete = discrete,
    .axis_value120 = value120,
    .axis_relative_direction = direction,
};

pub export fn seat_reset_scroll(s: *Seat) void {
    if (s.server != null) if (s.server.*.cancel_kinetic_scroll) |cancel| cancel(s.server.*.direct_input_owner);
    s.scrolling = false;
    s.wheel_remainder = @splat(0);
    s.panel_v120 = 0;
}

fn seat(data: Data) *Seat {
    return @ptrCast(@alignCast(data.?));
}

const Pointers = struct {
    owner: *Seat,
    link: [*c]c.struct_wl_list,

    fn next(self: *Pointers, minimum: c_int) ?*c.struct_wl_resource {
        const hover = self.owner.hover;
        if (hover == null or hover.*.base == null) return null;
        while (self.link != &self.owner.pointers) {
            const resource = c.wl_resource_from_link(self.link);
            self.link = self.link.*.next;
            if (c.wl_resource_get_client(resource) == c.wl_resource_get_client(hover.*.base) and
                c.wl_resource_get_version(resource) >= minimum) return resource;
        }
        return null;
    }
};

fn pointers(s: *Seat) Pointers {
    return .{ .owner = s, .link = s.pointers.next };
}

fn frame(data: Data, _: Pointer) callconv(.c) void {
    const s = seat(data);
    s.panel_v120 = 0;
    if (!s.scrolling) return;
    s.scrolling = false;
    var it = pointers(s);
    while (it.next(c.WL_POINTER_FRAME_SINCE_VERSION)) |r| c.wl_pointer_send_frame(r);
}

fn menuHost(s: *Seat) ?*const c.struct_desktop_host {
    if (!s.panel_hover or !s.active or s.server == null or s.server.*.locker != null) return null;
    const host: *const c.struct_desktop_host = s.server.*.desktop_input orelse return null;
    if (host.panel_scroll == null or host.menu_open == null or !host.menu_open.?(host.context)) return null;
    return host;
}

fn axis(data: Data, parent: Pointer, time: u32, id: u32, value: i32) callconv(.c) void {
    const s = seat(data);
    if (value != 0) s.start_tap = 0;
    c.idle_activity(s);
    if (menuHost(s)) |host| {
        if (id == c.WL_POINTER_AXIS_VERTICAL_SCROLL) {
            const discrete_steps = s.panel_v120;
            s.panel_v120 = 0;
            if (host.panel_scroll.?(host.context, c.wl_fixed_to_double(value), discrete_steps)) c.desktop_changed(s.server);
        }
        return;
    }
    if (comptime @hasDecl(@import("root"), "Host")) if (@import("native_tab_drag.zig").wheel(s, c.wl_fixed_to_double(value))) return;
    var it = pointers(s);
    while (it.next(1)) |r| c.wl_pointer_send_axis(r, time, id, value);
    s.scrolling = true;
    // Pre-v5 parents send a single axis without an explicit frame.
    if (parent != null and c.wl_pointer_get_version(parent) < c.WL_POINTER_FRAME_SINCE_VERSION) frame(data, parent);
}

fn source(data: Data, _: Pointer, kind: u32) callconv(.c) void {
    var it = pointers(seat(data));
    while (it.next(c.WL_POINTER_AXIS_SOURCE_SINCE_VERSION)) |r| {
        const legacy = kind == c.WL_POINTER_AXIS_SOURCE_WHEEL_TILT and c.wl_resource_get_version(r) < c.WL_POINTER_AXIS_SOURCE_WHEEL_TILT_SINCE_VERSION;
        c.wl_pointer_send_axis_source(r, if (legacy) c.WL_POINTER_AXIS_SOURCE_WHEEL else kind);
    }
}

fn stop(data: Data, _: Pointer, time: u32, id: u32) callconv(.c) void {
    const s = seat(data);
    var it = pointers(s);
    while (it.next(c.WL_POINTER_AXIS_STOP_SINCE_VERSION)) |r| c.wl_pointer_send_axis_stop(r, time, id);
    s.scrolling = true;
}

fn direction(data: Data, _: Pointer, id: u32, relative: u32) callconv(.c) void {
    var it = pointers(seat(data));
    while (it.next(c.WL_POINTER_AXIS_RELATIVE_DIRECTION_SINCE_VERSION)) |r| c.wl_pointer_send_axis_relative_direction(r, id, relative);
}

fn value120(data: Data, _: Pointer, id: u32, value: i32) callconv(.c) void {
    const s = seat(data);
    if (value != 0) s.start_tap = 0;
    if (menuHost(s) != null) {
        if (id == c.WL_POINTER_AXIS_VERTICAL_SCROLL) s.panel_v120 +|= value;
        return;
    }
    c.idle_activity(s);
    if (s.hover == null or id > c.WL_POINTER_AXIS_HORIZONTAL_SCROLL or value == 0) return;
    const total = @as(i64, s.wheel_remainder[id]) + value;
    const steps: i32 = @intCast(@divTrunc(total, step));
    s.wheel_remainder[id] = @intCast(@rem(total, step));
    var it = pointers(s);
    while (it.next(c.WL_POINTER_AXIS_DISCRETE_SINCE_VERSION)) |r| {
        if (c.wl_resource_get_version(r) >= c.WL_POINTER_AXIS_VALUE120_SINCE_VERSION)
            c.wl_pointer_send_axis_value120(r, id, value)
        else if (steps != 0)
            c.wl_pointer_send_axis_discrete(r, id, steps);
    }
}

fn discrete(data: Data, parent: Pointer, id: u32, steps: i32) callconv(.c) void {
    const result = @mulWithOverflow(steps, @as(i32, step));
    if (result[1] == 0) value120(data, parent, id, result[0]);
}

// Classic test scroll sends continuous/finger units directly, never wheel
// detents. A finger zero request ends both axes in a single pointer frame.
// Use the same listener functions as actual libinput and nested Wayland.
pub export fn seat_test_scroll(s: *Seat, time: u32, dx: i32, dy: i32, finger: bool, ending: bool) void {
    if (dx == 0 and dy == 0 and !ending) return;
    const hovered = s.hover;
    const panel = menuHost(s) != null;
    if (!panel) source(s, null, if (finger) c.WL_POINTER_AXIS_SOURCE_FINGER else c.WL_POINTER_AXIS_SOURCE_CONTINUOUS);
    for ([_]i32{ dy, dx }, 0..) |delta, id| {
        const axis_id: u32 = @intCast(id);
        if (ending) {
            if (!panel) stop(s, null, time, axis_id);
        } else if (delta != 0) {
            if (!panel) direction(s, null, axis_id, c.WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
            axis(s, null, time, axis_id, delta);
        }
        // A shell callback may retire the old hover. Never forward the next
        // axis or frame to a different client in the same IPC request.
        if (s.hover != hovered or (menuHost(s) != null) != panel) return;
    }
    frame(s, null);
}
