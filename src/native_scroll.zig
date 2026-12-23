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
    s.scrolling = false;
    s.wheel_remainder = @splat(0);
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
    if (!s.scrolling) return;
    s.scrolling = false;
    var it = pointers(s);
    while (it.next(c.WL_POINTER_FRAME_SINCE_VERSION)) |r| c.wl_pointer_send_frame(r);
}

fn axis(data: Data, parent: Pointer, time: u32, id: u32, value: i32) callconv(.c) void {
    const s = seat(data);
    c.idle_activity(s);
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
