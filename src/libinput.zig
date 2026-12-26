// Pointer identity, presentation and the libinput device-config API used by
// Control Center. The c_libinput module translates libinput.h.
//
// `wlr.InputDevice.getLibinputDevice()` returns a pointer to an opaque type
// from the wlroots facade's C import; since it carries no fields on either
// side, a plain `@ptrCast` onto libinput.h's own `struct libinput_device*`
// is safe and avoids needing to name that private type at all.
const wlr = @import("wlroots");
const c = @import("c_libinput");
const std = @import("std");
const identity = @import("pointer_identity.zig");
const presentation = @import("pointer_presentation.zig");
const backend_identity = @import("libinput_identity.zig");

pub const Identity = identity.Identity;
pub const Kind = presentation.Kind;
const raw = @import("libinput_device.zig");
pub const SetResult = raw.SetResult;

fn handle(device: *wlr.InputDevice) ?*c.libinput_device {
    return @ptrCast(device.getLibinputDevice() orelse return null);
}

/// Borrowed strings: copy before retaining beyond the live device's lifetime.
pub fn getName(device: *wlr.InputDevice) ?[]const u8 {
    const dev = handle(device) orelse return null;
    return std.mem.span(c.libinput_device_get_name(dev));
}

pub fn getSysname(device: *wlr.InputDevice) ?[]const u8 {
    const dev = handle(device) orelse return null;
    return std.mem.span(c.libinput_device_get_sysname(dev));
}

/// Owned display text; the caller can retain it after removal of the device.
pub fn getFriendlyName(a: std.mem.Allocator, device: *wlr.InputDevice) !?[]const u8 {
    const dev = handle(device) orelse return presentation.friendlyName(a, .{
        .primary = if (device.name) |name| std.mem.span(name) else null,
    });
    return raw.friendlyName(a, dev);
}

/// ID_INPUT_TRACKBALL is supplied by systemd's 70-mouse.hwdb. It recognizes
/// devices such as the Kensington Expert Mouse whose names omit "trackball".
/// Libinput's private ModelTrackball quirks are not a public classification API.
pub fn getKind(device: *wlr.InputDevice) Kind {
    const dev = handle(device) orelse return .pointer;
    return backend_identity.kind(dev);
}

pub fn isSettingsPointer(device: *wlr.InputDevice) bool {
    return raw.isSettingsPointer(handle(device) orelse return false);
}

pub fn isTouchpadCompanion(device: *wlr.InputDevice, touchpad: *wlr.InputDevice) bool {
    return raw.isTouchpadCompanion(handle(device) orelse return false, handle(touchpad) orelse return false);
}

/// The returned key owns its bytes and survives removal of the libinput device.
/// No sysname, sysfs input number, pointer address, or connection index is used.
pub fn getIdentity(device: *wlr.InputDevice) ?Identity {
    return backend_identity.get(handle(device) orelse return null, identity.pointer_prefix);
}

/// Same hardware facts in the touchscreen record key space.
pub fn getTouchIdentity(device: *wlr.InputDevice) ?Identity {
    return backend_identity.get(handle(device) orelse return null, identity.touch_prefix);
}

pub fn isTouchpad(device: *wlr.InputDevice) bool {
    return getKind(device) == .touchpad;
}

pub const TapButtonMap = raw.TapButtonMap;
pub const TapDragFingers = raw.TapDragFingers;

pub fn getPointerSpeed(device: *wlr.InputDevice) ?f64 {
    return raw.getPointerSpeed(handle(device) orelse return null);
}

pub fn setPointerSpeed(device: *wlr.InputDevice, value: f64) SetResult {
    return raw.setPointerSpeed(handle(device) orelse return .unsupported, value);
}

pub fn getNaturalScroll(device: *wlr.InputDevice) ?bool {
    return raw.getNaturalScroll(handle(device) orelse return null);
}

pub fn setNaturalScroll(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setNaturalScroll(handle(device) orelse return .unsupported, value);
}

pub fn getLeftHanded(device: *wlr.InputDevice) ?bool {
    return raw.getLeftHanded(handle(device) orelse return null);
}

pub fn setLeftHanded(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setLeftHanded(handle(device) orelse return .unsupported, value);
}

pub fn getTapToClick(device: *wlr.InputDevice) ?bool {
    return raw.getTapToClick(handle(device) orelse return null);
}

pub fn setTapToClick(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setTapToClick(handle(device) orelse return .unsupported, value);
}

pub fn getTapDrag(device: *wlr.InputDevice) ?bool {
    return raw.getTapDrag(handle(device) orelse return null);
}

pub fn setTapDrag(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setTapDrag(handle(device) orelse return .unsupported, value);
}

pub fn getDisableWhileTyping(device: *wlr.InputDevice) ?bool {
    return raw.getDisableWhileTyping(handle(device) orelse return null);
}

pub fn setDisableWhileTyping(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setDisableWhileTyping(handle(device) orelse return .unsupported, value);
}

pub fn getClickLock(device: *wlr.InputDevice) ?bool {
    return raw.getClickLock(handle(device) orelse return null);
}

pub fn setClickLock(device: *wlr.InputDevice, value: bool) SetResult {
    return raw.setClickLock(handle(device) orelse return .unsupported, value);
}

pub fn getTapButtonMap(device: *wlr.InputDevice) ?TapButtonMap {
    return raw.getTapButtonMap(handle(device) orelse return null);
}

pub fn setTapButtonMap(device: *wlr.InputDevice, value: TapButtonMap) SetResult {
    return raw.setTapButtonMap(handle(device) orelse return .unsupported, value);
}

pub fn getTapDragFingers(device: *wlr.InputDevice) ?TapDragFingers {
    return raw.getTapDragFingers(handle(device) orelse return null);
}

pub fn setTapDragFingers(device: *wlr.InputDevice, value: TapDragFingers) SetResult {
    return raw.setTapDragFingers(handle(device) orelse return .unsupported, value);
}
