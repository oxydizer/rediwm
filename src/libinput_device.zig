//! What a pointer device can be set to, on the libinput device itself. Both
//! backends use it: `libinput.zig` for the wlroots one, `native_settings.zig`
//! for the native one. A getter answers null when the device has no such setting.
const std = @import("std");
const c = @import("c_libinput");
const extended = @import("libinput_extended.zig");
const identity = @import("libinput_identity.zig");
const presentation = @import("pointer_presentation.zig");
pub const SetResult = extended.SetResult;

fn result(status: c.enum_libinput_config_status) SetResult {
    return switch (status) {
        c.LIBINPUT_CONFIG_STATUS_SUCCESS => .applied,
        c.LIBINPUT_CONFIG_STATUS_UNSUPPORTED => .unsupported,
        else => .failed,
    };
}

pub fn getPointerSpeed(dev: *c.libinput_device) ?f64 {
    if (c.libinput_device_config_accel_is_available(dev) == 0) return null;
    return c.libinput_device_config_accel_get_speed(dev);
}

pub fn setPointerSpeed(dev: *c.libinput_device, speed: f64) SetResult {
    if (c.libinput_device_config_accel_is_available(dev) == 0) return .unsupported;
    if (!std.math.isFinite(speed) or speed < -1 or speed > 1) return .failed;
    return result(c.libinput_device_config_accel_set_speed(dev, speed));
}

pub fn getNaturalScroll(dev: *c.libinput_device) ?bool {
    if (c.libinput_device_config_scroll_has_natural_scroll(dev) == 0) return null;
    return c.libinput_device_config_scroll_get_natural_scroll_enabled(dev) != 0;
}

pub fn setNaturalScroll(dev: *c.libinput_device, on: bool) SetResult {
    if (c.libinput_device_config_scroll_has_natural_scroll(dev) == 0) return .unsupported;
    return result(c.libinput_device_config_scroll_set_natural_scroll_enabled(dev, if (on) 1 else 0));
}

pub fn getLeftHanded(dev: *c.libinput_device) ?bool {
    if (c.libinput_device_config_left_handed_is_available(dev) == 0) return null;
    return c.libinput_device_config_left_handed_get(dev) != 0;
}

pub fn setLeftHanded(dev: *c.libinput_device, on: bool) SetResult {
    if (c.libinput_device_config_left_handed_is_available(dev) == 0) return .unsupported;
    return result(c.libinput_device_config_left_handed_set(dev, if (on) 1 else 0));
}

pub fn getTapToClick(dev: *c.libinput_device) ?bool {
    if (c.libinput_device_config_tap_get_finger_count(dev) == 0) return null;
    return c.libinput_device_config_tap_get_enabled(dev) == c.LIBINPUT_CONFIG_TAP_ENABLED;
}

pub fn getTapDrag(dev: *c.libinput_device) ?bool {
    if (c.libinput_device_config_tap_get_finger_count(dev) == 0) return null;
    return c.libinput_device_config_tap_get_drag_enabled(dev) == c.LIBINPUT_CONFIG_DRAG_ENABLED;
}

pub fn getDisableWhileTyping(dev: *c.libinput_device) ?bool {
    if (c.libinput_device_config_dwt_is_available(dev) == 0) return null;
    return c.libinput_device_config_dwt_get_enabled(dev) == c.LIBINPUT_CONFIG_DWT_ENABLED;
}

pub fn setTapToClick(dev: *c.libinput_device, on: bool) SetResult {
    if (c.libinput_device_config_tap_get_finger_count(dev) == 0) return .unsupported;
    const state: c.enum_libinput_config_tap_state = if (on) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED;
    return result(c.libinput_device_config_tap_set_enabled(dev, state));
}

pub fn setTapDrag(dev: *c.libinput_device, on: bool) SetResult {
    if (c.libinput_device_config_tap_get_finger_count(dev) == 0) return .unsupported;
    const state: c.enum_libinput_config_drag_state = if (on) c.LIBINPUT_CONFIG_DRAG_ENABLED else c.LIBINPUT_CONFIG_DRAG_DISABLED;
    return result(c.libinput_device_config_tap_set_drag_enabled(dev, state));
}

// DWT runs inside libinput and requires keyboard/touchpad pairing: an enabled
// flag alone does not prove typing is being suppressed. The ASUS USB keyboard
// 0b05:19b6 needs the installed 50-system-asus.quirks entry marking it internal.
// A malformed /etc/libinput/local-overrides.quirks can prevent the entire quirks
// database from loading, including that pairing fix. On our host this path was
// a directory, misleadingly reported by libinput 1.31.3 as "is an empty file".
// Diagnose with `libinput quirks validate --verbose`, then
// `libinput quirks list /dev/input/eventN` for the keyboard. Preserve the bad
// override under a backup name, validate again, and restart the compositor to
// recreate its libinput context. Test with `libinput debug-events --enable-dwt
// --show-keycodes --verbose` while typing and moving on the touchpad's center;
// edge-palm rejection alone is not evidence of DWT. This command creates its
// own context, so its enabled state does not verify the compositor's setting.
pub fn setDisableWhileTyping(dev: *c.libinput_device, on: bool) SetResult {
    if (c.libinput_device_config_dwt_is_available(dev) == 0) return .unsupported;
    const state: c.enum_libinput_config_dwt_state = if (on) c.LIBINPUT_CONFIG_DWT_ENABLED else c.LIBINPUT_CONFIG_DWT_DISABLED;
    return result(c.libinput_device_config_dwt_set_enabled(dev, state));
}

// Both backends call the same version-gated raw-device policy.
const InputConfig = @import("config").loader.InputConfig;
pub const TapButtonMap = InputConfig.TapButtonMap;
pub const TapDragFingers = InputConfig.TapDragFingers;

pub fn getClickLock(dev: *c.libinput_device) ?bool {
    return extended.getClickLock(c, dev);
}

pub fn setClickLock(dev: *c.libinput_device, enabled: bool) SetResult {
    return extended.setClickLock(c, dev, enabled);
}

pub fn getTapButtonMap(dev: *c.libinput_device) ?TapButtonMap {
    const map = extended.getTapButtonMap(c, dev) orelse return null;
    return @fromBackingInt(@intCast(@backingInt(map)));
}

pub fn setTapButtonMap(dev: *c.libinput_device, map: TapButtonMap) SetResult {
    return extended.setTapButtonMap(c, dev, @fromBackingInt(@intCast(@backingInt(map))));
}

pub fn getTapDragFingers(dev: *c.libinput_device) ?TapDragFingers {
    const fingers = extended.getTapDragFingers(c, dev) orelse return null;
    return @fromBackingInt(@intCast(@backingInt(fingers)));
}

pub fn setTapDragFingers(dev: *c.libinput_device, fingers: TapDragFingers) SetResult {
    return extended.setTapDragFingers(c, dev, @fromBackingInt(@intCast(@backingInt(fingers))));
}

/// Owned display text; the caller can retain it after removal of the device.
pub fn friendlyName(a: std.mem.Allocator, dev: *c.libinput_device) !?[]const u8 {
    const primary = std.mem.span(c.libinput_device_get_name(dev));
    if (try presentation.friendlyName(a, .{ .primary = primary })) |name| return name;
    const udev = c.libinput_device_get_udev_device(dev) orelse return null;
    defer _ = c.udev_device_unref(udev);
    return presentation.friendlyName(a, .{
        .vendor = identity.property(udev, "ID_VENDOR_FROM_DATABASE") orelse identity.property(udev, "ID_VENDOR"),
        .model = identity.property(udev, "ID_MODEL_FROM_DATABASE") orelse identity.property(udev, "ID_MODEL"),
    });
}

/// Settings defaults to physical pointing devices. Composite HID keyboards
/// can expose wheels and even full mouse reports for macros; leave those in
/// the optional full list. Never filter a touchpad, trackball or pointing stick
/// merely because it shares a keyboard interface.
pub fn isSettingsPointer(dev: *c.libinput_device) bool {
    const kind = identity.kind(dev);
    if (kind == .touchpad or kind == .trackball) return true;
    if (c.libinput_device_get_udev_device(dev)) |udev| {
        defer _ = c.udev_device_unref(udev);
        if (identity.propertyFlag(udev, "ID_INPUT_POINTINGSTICK")) return true;
        if (std.mem.eql(u8, identity.ancestorAttribute(udev, "bInterfaceClass") orelse "", "03") and
            std.mem.eql(u8, identity.ancestorAttribute(udev, "bInterfaceProtocol") orelse "", "01")) return false;
    }
    if (kind == .mouse) return true;
    if (c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_KEYBOARD) != 0) return false;
    return getPointerSpeed(dev) != null or getNaturalScroll(dev) != null or getLeftHanded(dev) != null;
}

/// Some touchpads expose a second, compatibility mouse interface. Only hide
/// that interface when its actual touchpad is connected in the same libinput
/// group. A paired pointing stick is a separate physical control.
pub fn isTouchpadCompanion(dev: *c.libinput_device, touchpad: *c.libinput_device) bool {
    if (identity.kind(dev) != .mouse or identity.kind(touchpad) != .touchpad) return false;
    if (c.libinput_device_get_udev_device(dev)) |udev| {
        defer _ = c.udev_device_unref(udev);
        if (identity.propertyFlag(udev, "ID_INPUT_POINTINGSTICK")) return false;
    }
    const group = c.libinput_device_get_device_group(dev) orelse return false;
    return group == c.libinput_device_get_device_group(touchpad);
}
