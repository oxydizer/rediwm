//! Shared, version-gated libinput 1.33 configuration. Both backends pass
//! the raw libinput device with their own header-backed C bindings.
pub const SetResult = enum { applied, unsupported, failed };
pub const TapButtonMap = enum { device_default, lrm, lmr, lrn };
pub const TapDragFingers = enum { device_default, single, single_two, single_two_three };

fn result(comptime c: type, status: c.enum_libinput_config_status) SetResult {
    return switch (status) {
        c.LIBINPUT_CONFIG_STATUS_SUCCESS => .applied,
        c.LIBINPUT_CONFIG_STATUS_UNSUPPORTED => .unsupported,
        else => .failed,
    };
}

pub fn getClickLock(comptime c: type, dev: anytype) ?bool {
    if (!@hasDecl(c, "libinput_device_config_click_lock_get_modes")) return null;
    if (c.libinput_device_config_click_lock_get_modes(dev) & c.LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT == 0) return null;
    return c.libinput_device_config_click_lock_get_mode(dev) == c.LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT;
}

pub fn setClickLock(comptime c: type, dev: anytype, enabled: bool) SetResult {
    if (!@hasDecl(c, "libinput_device_config_click_lock_set_mode")) return .unsupported;
    if (getClickLock(c, dev) == null) return .unsupported;
    return result(c, c.libinput_device_config_click_lock_set_mode(dev, if (enabled) c.LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT else c.LIBINPUT_CONFIG_CLICK_LOCK_DISABLED));
}

pub fn getTapButtonMap(comptime c: type, dev: anytype) ?TapButtonMap {
    if (!@hasDecl(c, "LIBINPUT_CONFIG_TAP_MAP_LRN")) return null;
    if (c.libinput_device_config_tap_get_finger_count(dev) < 3) return null;
    return switch (c.libinput_device_config_tap_get_button_map(dev)) {
        c.LIBINPUT_CONFIG_TAP_MAP_LRM => .lrm,
        c.LIBINPUT_CONFIG_TAP_MAP_LMR => .lmr,
        c.LIBINPUT_CONFIG_TAP_MAP_LRN => .lrn,
        else => null,
    };
}

pub fn setTapButtonMap(comptime c: type, dev: anytype, map: TapButtonMap) SetResult {
    if (!@hasDecl(c, "LIBINPUT_CONFIG_TAP_MAP_LRN")) return .unsupported;
    if (getTapButtonMap(c, dev) == null) return .unsupported;
    const mode: c.enum_libinput_config_tap_button_map = switch (map) {
        .device_default => c.libinput_device_config_tap_get_default_button_map(dev),
        .lrm => c.LIBINPUT_CONFIG_TAP_MAP_LRM,
        .lmr => c.LIBINPUT_CONFIG_TAP_MAP_LMR,
        .lrn => c.LIBINPUT_CONFIG_TAP_MAP_LRN,
    };
    if (c.libinput_device_config_tap_get_button_map(dev) == mode) return .applied;
    return result(c, c.libinput_device_config_tap_set_button_map(dev, mode));
}

pub fn getTapDragFingers(comptime c: type, dev: anytype) ?TapDragFingers {
    if (!@hasDecl(c, "libinput_device_config_tap_get_multi_finger_drag_enabled")) return null;
    if (c.libinput_device_config_tap_get_finger_count(dev) < 2) return null;
    return switch (c.libinput_device_config_tap_get_multi_finger_drag_enabled(dev)) {
        c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY => .single,
        c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER => .single_two,
        c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER => .single_two_three,
        else => null,
    };
}

pub fn setTapDragFingers(comptime c: type, dev: anytype, fingers: TapDragFingers) SetResult {
    if (!@hasDecl(c, "libinput_device_config_tap_set_multi_finger_drag_enabled")) return .unsupported;
    if (getTapDragFingers(c, dev) == null) return .unsupported;
    const mode: c.enum_libinput_config_multi_finger_drag_state = switch (fingers) {
        .device_default => c.libinput_device_config_tap_get_default_multi_finger_drag_enabled(dev),
        .single => c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY,
        .single_two => c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER,
        .single_two_three => c.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER,
    };
    if (c.libinput_device_config_tap_get_multi_finger_drag_enabled(dev) == mode) return .applied;
    return result(c, c.libinput_device_config_tap_set_multi_finger_drag_enabled(dev, mode));
}

const testing = @import("std").testing;

const Fixture = struct {
    pub const enum_libinput_config_status = u32;
    pub const enum_libinput_config_tap_button_map = u32;
    pub const enum_libinput_config_multi_finger_drag_state = u32;
    pub const LIBINPUT_CONFIG_STATUS_SUCCESS = 0;
    pub const LIBINPUT_CONFIG_STATUS_UNSUPPORTED = 1;
    pub const LIBINPUT_CONFIG_CLICK_LOCK_DISABLED = 1;
    pub const LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT = 2;
    pub const LIBINPUT_CONFIG_TAP_MAP_LRM = 11;
    pub const LIBINPUT_CONFIG_TAP_MAP_LMR = 12;
    pub const LIBINPUT_CONFIG_TAP_MAP_LRN = 13;
    pub const LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY = 21;
    pub const LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER = 22;
    pub const LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER = 23;

    const Device = struct {
        modes: u32 = LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT,
        lock: u32 = LIBINPUT_CONFIG_CLICK_LOCK_DISABLED,
        fingers: i32 = 3,
        map: u32 = LIBINPUT_CONFIG_TAP_MAP_LRM,
        drag: u32 = LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER,
        default_map: u32 = LIBINPUT_CONFIG_TAP_MAP_LMR,
        default_drag: u32 = LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER,
        status: u32 = LIBINPUT_CONFIG_STATUS_SUCCESS,
        writes: usize = 0,
    };

    pub fn libinput_device_config_click_lock_get_modes(d: *Device) u32 {
        return d.modes;
    }
    pub fn libinput_device_config_click_lock_get_mode(d: *Device) u32 {
        return d.lock;
    }
    pub fn libinput_device_config_click_lock_set_mode(d: *Device, mode: u32) u32 {
        d.writes += 1;
        if (d.status == LIBINPUT_CONFIG_STATUS_SUCCESS) d.lock = mode;
        return d.status;
    }
    pub fn libinput_device_config_tap_get_finger_count(d: *Device) i32 {
        return d.fingers;
    }
    pub fn libinput_device_config_tap_get_button_map(d: *Device) u32 {
        return d.map;
    }
    pub fn libinput_device_config_tap_get_default_button_map(d: *Device) u32 {
        return d.default_map;
    }
    pub fn libinput_device_config_tap_set_button_map(d: *Device, mode: u32) u32 {
        d.writes += 1;
        if (d.status == LIBINPUT_CONFIG_STATUS_SUCCESS) d.map = mode;
        return d.status;
    }
    pub fn libinput_device_config_tap_get_multi_finger_drag_enabled(d: *Device) u32 {
        return d.drag;
    }
    pub fn libinput_device_config_tap_get_default_multi_finger_drag_enabled(d: *Device) u32 {
        return d.default_drag;
    }
    pub fn libinput_device_config_tap_set_multi_finger_drag_enabled(d: *Device, mode: u32) u32 {
        d.writes += 1;
        if (d.status == LIBINPUT_CONFIG_STATUS_SUCCESS) d.drag = mode;
        return d.status;
    }
};

test "older libinput headers need no optional declarations or device writes" {
    const Older = struct {};
    try testing.expectEqual(@as(?bool, null), getClickLock(Older, {}));
    try testing.expectEqual(SetResult.unsupported, setClickLock(Older, {}, true));
    try testing.expectEqual(@as(?TapButtonMap, null), getTapButtonMap(Older, {}));
    try testing.expectEqual(SetResult.unsupported, setTapButtonMap(Older, {}, .lrn));
    try testing.expectEqual(@as(?TapDragFingers, null), getTapDragFingers(Older, {}));
    try testing.expectEqual(SetResult.unsupported, setTapDragFingers(Older, {}, .single));
}

test "configured options and explicit hardware defaults share the raw policy" {
    var d: Fixture.Device = .{};
    try testing.expectEqual(SetResult.applied, setClickLock(Fixture, &d, true));
    try testing.expectEqual(@as(?bool, true), getClickLock(Fixture, &d));
    try testing.expectEqual(SetResult.applied, setClickLock(Fixture, &d, false));
    try testing.expectEqual(@as(?bool, false), getClickLock(Fixture, &d));
    for ([_]TapButtonMap{ .lrm, .lmr, .lrn }) |map| {
        try testing.expectEqual(SetResult.applied, setTapButtonMap(Fixture, &d, map));
        try testing.expectEqual(@as(?TapButtonMap, map), getTapButtonMap(Fixture, &d));
    }
    try testing.expectEqual(SetResult.applied, setTapButtonMap(Fixture, &d, .device_default));
    try testing.expectEqual(@as(?TapButtonMap, .lmr), getTapButtonMap(Fixture, &d));
    for ([_]TapDragFingers{ .single, .single_two, .single_two_three }) |fingers| {
        try testing.expectEqual(SetResult.applied, setTapDragFingers(Fixture, &d, fingers));
        try testing.expectEqual(@as(?TapDragFingers, fingers), getTapDragFingers(Fixture, &d));
    }
    try testing.expectEqual(SetResult.applied, setTapDragFingers(Fixture, &d, .device_default));
    try testing.expectEqual(@as(?TapDragFingers, .single_two), getTapDragFingers(Fixture, &d));
    const writes = d.writes;
    try testing.expectEqual(SetResult.applied, setTapButtonMap(Fixture, &d, .device_default));
    try testing.expectEqual(SetResult.applied, setTapDragFingers(Fixture, &d, .device_default));
    try testing.expectEqual(writes, d.writes);
}

test "unsupported devices are never written and driver failures are reported" {
    var d: Fixture.Device = .{ .modes = 0, .fingers = 1 };
    try testing.expectEqual(SetResult.unsupported, setClickLock(Fixture, &d, true));
    try testing.expectEqual(SetResult.unsupported, setTapButtonMap(Fixture, &d, .lrn));
    try testing.expectEqual(SetResult.unsupported, setTapDragFingers(Fixture, &d, .single));
    try testing.expectEqual(@as(usize, 0), d.writes);
    d.fingers = 2;
    try testing.expectEqual(SetResult.unsupported, setTapButtonMap(Fixture, &d, .lrn));
    d.status = 42;
    try testing.expectEqual(SetResult.failed, setTapDragFingers(Fixture, &d, .single));
    try testing.expectEqual(@as(usize, 1), d.writes);
    try testing.expectEqual(Fixture.LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER, d.drag);
}
