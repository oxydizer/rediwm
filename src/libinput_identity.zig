//! Read libinput hardware facts independently of the compositor backend.
const std = @import("std");
const c = @import("c_libinput");
const identity = @import("pointer_identity.zig");
const presentation = @import("pointer_presentation.zig");

/// Build the owned stable key while the udev device (and its strings) live.
pub fn get(dev: *c.libinput_device, comptime prefix: []const u8) ?identity.Identity {
    const udev = c.libinput_device_get_udev_device(dev) orelse return null;
    defer _ = c.udev_device_unref(udev);
    return identity.build(prefix, .{
        .bus = busType(dev, udev) orelse return null,
        .vendor = c.libinput_device_get_id_vendor(dev),
        .product = c.libinput_device_get_id_product(dev),
        .name = std.mem.span(c.libinput_device_get_name(dev)),
        .uniq = ancestorAttribute(udev, "uniq"),
        .serial = property(udev, "ID_SERIAL_SHORT"),
        .interface = property(udev, "ID_USB_INTERFACE_NUM") orelse ancestorAttribute(udev, "bInterfaceNumber"),
        .path = property(udev, "ID_PATH"),
    });
}

pub fn kind(dev: *c.libinput_device) presentation.Kind {
    var tags: presentation.Tags = .{ .tap = c.libinput_device_config_tap_get_finger_count(dev) > 0 };
    if (c.libinput_device_get_udev_device(dev)) |udev| {
        defer _ = c.udev_device_unref(udev);
        tags.touchpad = propertyFlag(udev, "ID_INPUT_TOUCHPAD");
        tags.trackball = propertyFlag(udev, "ID_INPUT_TRACKBALL");
        tags.mouse = propertyFlag(udev, "ID_INPUT_MOUSE");
    }
    return presentation.classify(tags);
}

/// libinput_device_get_id_bustype() is new in libinput 1.26 (Ubuntu 24.04 has
/// 1.25). Older headers read the same value, the kernel's input_id.bustype, from
/// the input device's sysfs `id/bustype` (hex), which is what udev rules match.
fn busType(dev: *c.libinput_device, udev: *c.udev_device) ?u32 {
    if (@hasDecl(c, "libinput_device_get_id_bustype")) return c.libinput_device_get_id_bustype(dev);
    const text = ancestorAttribute(udev, "id/bustype") orelse return null;
    return std.fmt.parseUnsigned(u32, std.mem.trim(u8, text, " \n"), 16) catch null;
}

pub fn property(device: *c.udev_device, key: [*:0]const u8) ?[]const u8 {
    const value = c.udev_device_get_property_value(device, key) orelse return null;
    return std.mem.span(value);
}

pub fn propertyFlag(device: *c.udev_device, key: [*:0]const u8) bool {
    return std.mem.eql(u8, property(device, key) orelse "", "1");
}

pub fn ancestorAttribute(device: *c.udev_device, key: [*:0]const u8) ?[]const u8 {
    var ancestor: ?*c.udev_device = device;
    while (ancestor) |current| : (ancestor = c.udev_device_get_parent(current)) {
        if (c.udev_device_get_sysattr_value(current, key)) |value| {
            const bytes = std.mem.span(value);
            if (bytes.len != 0) return bytes;
        }
    }
    return null;
}
