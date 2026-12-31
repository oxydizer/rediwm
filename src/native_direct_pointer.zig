// Apply the same persistent pointer preferences as the default backend.
// Device identity is independent of the current output and connection order.
const std = @import("std");
const c = @import("native_scene");
const extended = @import("libinput_extended.zig");
const wl = @import("native_resource.zig");
const allocator = std.heap.c_allocator;
const Device = c.struct_libinput_device;
const Pointers = c.struct_direct_pointers;

/// Never reused, unlike an address: a stale request finds no device.
var next_token: u64 = 0;

const Pointer = struct {
    link: c.struct_wl_list,
    device: ?*Device,
    token: u64,
    info: c.struct_pointer_info,
    ambiguous: bool,
    strict: bool = false,

    fn release(self: *Pointer) void {
        c.wl_list_remove(&self.link);
        _ = c.libinput_device_unref(self.device);
        allocator.destroy(self);
    }
};
const Iterator = wl.Iterator(Pointer, "link");

export fn direct_pointers_init(pointers: *Pointers, host: ?*const c.struct_desktop_host) void {
    c.wl_list_init(&pointers.devices);
    pointers.host = host;
}

fn applied(status: c.enum_libinput_config_status, setting: []const u8) void {
    if (status != c.LIBINPUT_CONFIG_STATUS_SUCCESS and status != c.LIBINPUT_CONFIG_STATUS_UNSUPPORTED)
        std.debug.print("native input: could not apply pointer setting '{s}'\n", .{setting});
}

fn appliedExtended(status: extended.SetResult, setting: []const u8) void {
    if (status == .failed) std.debug.print("native input: could not apply pointer setting '{s}'\n", .{setting});
}

fn apply(pointers: *Pointers, pointer: *Pointer) void {
    const device = pointer.device;
    const id: [*c]const u8 = if (pointer.info.id[0] != 0 and !pointer.ambiguous) &pointer.info.id else null;
    const host = pointers.host;
    var settings: c.struct_pointer_settings = undefined;
    host.*.pointer_settings.?(host.*.context, id, pointer.info.touchpad, &settings);
    pointer.strict = pointer.info.touchpad and settings.strict_disable_while_typing;
    if (c.libinput_device_config_accel_is_available(device) != 0)
        applied(c.libinput_device_config_accel_set_speed(device, settings.speed), "pointer_speed");
    if (c.libinput_device_config_left_handed_is_available(device) != 0)
        applied(c.libinput_device_config_left_handed_set(device, @intFromBool(settings.left_handed)), "left_handed");
    if (c.libinput_device_config_scroll_has_natural_scroll(device) != 0)
        applied(c.libinput_device_config_scroll_set_natural_scroll_enabled(device, @intFromBool(settings.natural_scroll)), "natural_scroll");
    if (c.libinput_device_config_tap_get_finger_count(device) > 0) {
        applied(c.libinput_device_config_tap_set_enabled(device, if (settings.tap) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED), "tap_to_click");
        applied(c.libinput_device_config_tap_set_drag_enabled(device, if (settings.tap_drag) c.LIBINPUT_CONFIG_DRAG_ENABLED else c.LIBINPUT_CONFIG_DRAG_DISABLED), "tap_drag");
    }
    appliedExtended(extended.setClickLock(c, device, settings.click_lock), "click_lock");
    appliedExtended(extended.setTapButtonMap(c, device, switch (settings.tap_map) {
        c.DESKTOP_TAP_MAP_LRM => .lrm,
        c.DESKTOP_TAP_MAP_LMR => .lmr,
        c.DESKTOP_TAP_MAP_LRN => .lrn,
        else => .device_default,
    }), "tap_button_map");
    appliedExtended(extended.setTapDragFingers(c, device, switch (settings.tap_drag_fingers) {
        c.DESKTOP_TAP_DRAG_SINGLE => .single,
        c.DESKTOP_TAP_DRAG_SINGLE_TWO => .single_two,
        c.DESKTOP_TAP_DRAG_SINGLE_TWO_THREE => .single_two_three,
        else => .device_default,
    }), "tap_drag_fingers");
    if (c.libinput_device_config_dwt_is_available(device) != 0)
        applied(c.libinput_device_config_dwt_set_enabled(device, if (settings.disable_while_typing) c.LIBINPUT_CONFIG_DWT_ENABLED else c.LIBINPUT_CONFIG_DWT_DISABLED), "disable_while_typing");
}

export fn direct_pointer_added(pointers: *Pointers, device: ?*Device) bool {
    const pointer = allocator.create(Pointer) catch return false;
    next_token += 1;
    pointer.* = .{ .link = undefined, .token = next_token, .device = c.libinput_device_ref(device), .info = .{}, .ambiguous = false };
    pointers.host.*.pointer_info.?(pointers.host.*.context, device, &pointer.info);
    const id = &pointer.info.id;
    id[id.len - 1] = 0;
    // A collision is ambiguous for the lifetime of each live peer. Restore
    // both to the defaults, even if one was already configured by its key.
    if (id[0] != 0) {
        var others = Iterator.init(&pointers.devices);
        while (others.next()) |other| {
            if (c.strcmp(id, &other.info.id) != 0) continue;
            pointer.ambiguous = true;
            other.ambiguous = true;
            apply(pointers, other);
        }
    }
    c.wl_list_insert(&pointers.devices, &pointer.link);
    apply(pointers, pointer);
    return true;
}

export fn direct_pointer_removed(pointers: *Pointers, device: ?*Device) void {
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| if (pointer.device == device) return pointer.release();
}

/// Live devices for Settings; an ambiguous identity is not editable.
pub fn list(pointers: *Pointers, out: []c.struct_desktop_input_device) usize {
    var count: usize = 0;
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| {
        if (count == out.len) break;
        out[count] = .{ .token = pointer.token, .handle = pointer.device };
        if (!pointer.ambiguous) out[count].id = pointer.info.id;
        count += 1;
    }
    return count;
}

// A live registration token pairs edges. Settings IDs and device addresses
// may recur, and neither establishes physical provenance.
pub fn mouseToken(pointers: *Pointers, device: ?*Device) ?u64 {
    const source = device orelse return null;
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| {
        if (pointer.device != source) continue;
        if (!@import("input/strict_dwt.zig").physical(c, source, "ID_INPUT_MOUSE")) return null;
        return pointer.token;
    }
    return null;
}

pub fn strictEnabled(pointers: *Pointers, device: ?*Device) bool {
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| if (pointer.device == device) return pointer.strict;
    return false;
}

// Re-resolve each device from current host preferences. This retains both
// the device references and their collision identities across live changes.
export fn direct_pointers_refresh(pointers: *Pointers) void {
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| apply(pointers, pointer);
}

export fn direct_pointers_finish(pointers: *Pointers) void {
    var it = Iterator.init(&pointers.devices);
    while (it.next()) |pointer| pointer.release();
}
