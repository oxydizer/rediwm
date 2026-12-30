// Resolve stable touchscreen assignments against the current logical output
// geometry. No configuration allocation or hardware query occurs on touch.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const allocator = std.heap.c_allocator;
const Device = c.struct_libinput_device;
const Touches = c.struct_direct_touches;
const Mapping = c.struct_touch_mapping;
const Box = c.struct_rediwm_snap;
const Name = @FieldType(c.struct_output_mode, "name");

/// Never reused, unlike an address: a stale request finds no device.
var next_token: u64 = 0;

const Touch = struct {
    link: c.struct_wl_list,
    device: ?*Device,
    token: u64,
    info: c.struct_touch_info,
    wanted: Name = @splat(0),
    configured: bool = false,
    ambiguous: bool = false,

    fn release(self: *Touch) void {
        c.wl_list_remove(&self.link);
        _ = c.libinput_device_unref(self.device);
        allocator.destroy(self);
    }
};
const Iterator = wl.Iterator(Touch, "link");

comptime {
    // Native output names and touchscreen mapping storage must agree.
    std.debug.assert(@sizeOf(Name) == c.NATIVE_OUTPUT_NAME_CAPACITY);
}

fn builtin(name: [*:0]const u8) bool {
    const text = std.mem.span(name);
    inline for (.{ "eDP", "LVDS", "DSI" }) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    return false;
}

export fn direct_touch_select(heads: [*c]const c.struct_output_head, count: c_uint, layout: Box, configured: bool, wanted: [*c]const u8, reported: bool, backend: [*c]const u8, result: *Mapping) bool {
    if (count == 0) return false;
    const name = if (configured) wanted else if (reported) backend else null;
    for (heads[0..count]) |*head| {
        const matches = if (name != null) name[0] != 0 and c.strcmp(&head.mode.name, name) == 0 else builtin(@ptrCast(&head.mode.name));
        if (!matches or head.box.width <= 0 or head.box.height <= 0) continue;
        result.* = .{ .box = head.box, .output = true, .transform = head.mode.transform };
        return true;
    }
    if (configured or layout.width <= 0 or layout.height <= 0) return false;
    result.* = .{ .box = layout };
    return true;
}

fn float(value: i32) f64 {
    return @floatFromInt(value);
}

fn limit(value: f64, start: i32, size: i32) f64 {
    return @max(float(start), @min(value, float(start) + float(size) - 1));
}

fn sideways(mapping: *const Mapping) bool {
    return mapping.output and mapping.transform & 1 != 0;
}
pub export fn direct_touch_input_width(mapping: *const Mapping) c_int {
    return if (sideways(mapping)) mapping.box.height else mapping.box.width;
}
pub export fn direct_touch_input_height(mapping: *const Mapping) c_int {
    return if (sideways(mapping)) mapping.box.width else mapping.box.height;
}

export fn direct_touch_position(mapping: *const Mapping, local_x: f64, local_y: f64, x: *f64, y: *f64) void {
    const box = mapping.box;
    var px = local_x;
    var py = local_y;
    if (mapping.output and mapping.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) {
        // This is exactly the destination-to-source transform used by scanout.
        // Normalize before swapping axes; the scale and logical origin do not
        // belong to the physical touch device.
        var u: f64 = undefined;
        var v: f64 = undefined;
        if (c.surface_source_uv(mapping.transform, px / float(direct_touch_input_width(mapping)), py / float(direct_touch_input_height(mapping)), &u, &v)) {
            px = u * float(box.width);
            py = v * float(box.height);
        }
    }
    x.* = float(box.x) + px;
    y.* = float(box.y) + py;
    if (mapping.output) {
        // A point at the last edge of a mapped screen must not spill into
        // another connector with an adjacent logical rectangle.
        x.* = limit(x.*, box.x, box.width);
        y.* = limit(y.*, box.y, box.height);
    }
}

export fn direct_touches_init(touches: *Touches, host: ?*const c.struct_desktop_host) void {
    c.wl_list_init(&touches.devices);
    touches.host = host;
}

fn resolve(touches: *Touches, touch: *Touch) void {
    const host = touches.host;
    touch.wanted = @splat(0);
    touch.configured = !touch.ambiguous and touch.info.id[0] != 0 and
        host.*.touch_output.?(host.*.context, &touch.info.id, &touch.wanted, touch.wanted.len);
    touch.wanted[touch.wanted.len - 1] = 0;
}

export fn direct_touch_added(touches: *Touches, device: ?*Device, collision: *bool) bool {
    const touch = allocator.create(Touch) catch return false;
    next_token += 1;
    touch.* = .{ .link = undefined, .token = next_token, .device = c.libinput_device_ref(device), .info = .{} };
    touches.host.*.touch_info.?(touches.host.*.context, device, &touch.info);
    const info = &touch.info;
    info.id[info.id.len - 1] = 0;
    info.reported_output[info.reported_output.len - 1] = 0;
    collision.* = false;
    if (info.id[0] != 0) {
        var others = Iterator.init(&touches.devices);
        while (others.next()) |other| {
            if (c.strcmp(&info.id, &other.info.id) != 0) continue;
            collision.* = true;
            touch.ambiguous = true;
            other.ambiguous = true;
            resolve(touches, other);
        }
    }
    c.wl_list_insert(&touches.devices, &touch.link);
    resolve(touches, touch);
    return true;
}

/// Resolve each device from the current host preferences. True when one of
/// them now works somewhere else, or nowhere.
export fn direct_touches_refresh(touches: *Touches) bool {
    var moved = false;
    var it = Iterator.init(&touches.devices);
    while (it.next()) |touch| {
        const configured = touch.configured;
        const wanted = touch.wanted;
        resolve(touches, touch);
        if (touch.configured != configured or c.strcmp(&touch.wanted, &wanted) != 0) moved = true;
    }
    return moved;
}
pub const refresh = direct_touches_refresh;

/// Live devices for Settings, with the output each one works on.
pub fn list(touches: *Touches, server: *const c.struct_server, out: []c.struct_desktop_input_device) usize {
    var count: usize = 0;
    var it = Iterator.init(&touches.devices);
    while (it.next()) |touch| {
        if (count == out.len) break;
        const item = &out[count];
        item.* = .{ .token = touch.token, .handle = touch.device, .touch = true, .touch_reported = touch.info.reported };
        if (!touch.ambiguous) item.id = touch.info.id;
        var mapping: Mapping = undefined;
        if (direct_touch_select(&server.heads, server.head_count, server.logical, touch.configured, &touch.wanted, touch.info.reported, &touch.info.reported_output, &mapping)) {
            item.touch_mapped = true;
            if (mapping.output) for (server.heads[0..server.head_count]) |*head| {
                if (std.meta.eql(head.box, mapping.box)) item.output = head.mode.name;
            };
        }
        count += 1;
    }
    return count;
}

export fn direct_touch_removed(touches: *Touches, device: ?*Device) bool {
    var it = Iterator.init(&touches.devices);
    while (it.next()) |touch| {
        if (touch.device != device) continue;
        touch.release();
        return true;
    }
    return false;
}

export fn direct_touches_finish(touches: *Touches) void {
    var it = Iterator.init(&touches.devices);
    while (it.next()) |touch| touch.release();
}

export fn direct_touch_mapping(touches: *Touches, device: ?*Device, server: *const c.struct_server, result: *Mapping) bool {
    var it = Iterator.init(&touches.devices);
    while (it.next()) |touch| {
        if (touch.device != device) continue;
        return direct_touch_select(&server.heads, server.head_count, server.logical, touch.configured, &touch.wanted, touch.info.reported, &touch.info.reported_output, result);
    }
    return false;
}
