//! The native shell supports only actions backed by its real implementations.
//! An explicitly loaded configuration never falls through to hard-coded keys.
const std = @import("std");
const native = @import("c_native");
const c = @import("c_gfx");
const keybinds = @import("config").keybinds;

pub fn configured(action: ?keybinds.Action, auth: bool, recorder: bool) c_int {
    return switch (action orelse return native.SHORTCUT_NONE) {
        .noop => native.SHORTCUT_NOOP,
        .focus_next => native.SHORTCUT_NEXT,
        .focus_prev => native.SHORTCUT_PREVIOUS,
        .close_window => native.SHORTCUT_CLOSE,
        .toggle_maximize => native.SHORTCUT_MAXIMIZE,
        .toggle_fullscreen => native.SHORTCUT_FULLSCREEN,
        .toggle_start_menu => native.SHORTCUT_START,
        .toggle_power_menu => native.SHORTCUT_POWER,
        .toggle_emoji => native.SHORTCUT_EMOJI,
        .lock_screen => if (auth) native.SHORTCUT_LOCK else native.SHORTCUT_NONE,
        .record_screen => if (recorder) native.SHORTCUT_RECORD_SCREEN else native.SHORTCUT_NONE,
        .screenshot_region => native.SHORTCUT_SCREENSHOT_REGION,
        .screenshot_output => native.SHORTCUT_SCREENSHOT_OUTPUT,
        else => native.SHORTCUT_NONE,
    };
}

pub fn fallback(mods: keybinds.ModifierMask, sym: u32, auth: bool, recorder: bool) c_int {
    if (mods.logo and !mods.ctrl and !mods.alt and !mods.shift) return switch (sym) {
        c.XKB_KEY_l => if (auth) native.SHORTCUT_LOCK else native.SHORTCUT_NONE,
        c.XKB_KEY_f => native.SHORTCUT_FULLSCREEN,
        c.XKB_KEY_m => native.SHORTCUT_MAXIMIZE,
        c.XKB_KEY_space => native.SHORTCUT_START,
        else => native.SHORTCUT_NONE,
    };
    if (mods.ctrl and !mods.logo and !mods.alt and !mods.shift and sym == c.XKB_KEY_period) return native.SHORTCUT_EMOJI;
    if (mods.ctrl and mods.shift and !mods.alt and !mods.logo and (sym == c.XKB_KEY_r or sym == c.XKB_KEY_R)) return if (recorder) native.SHORTCUT_RECORD_SCREEN else native.SHORTCUT_NONE;
    if (mods.ctrl and mods.shift and !mods.alt and !mods.logo and (sym == c.XKB_KEY_s or sym == c.XKB_KEY_S)) return native.SHORTCUT_SCREENSHOT_REGION;
    if (!mods.ctrl and !mods.alt and !mods.shift and !mods.logo and (sym == c.XKB_KEY_Print or sym == c.XKB_KEY_Sys_Req)) return native.SHORTCUT_SCREENSHOT_OUTPUT;
    if (!mods.alt or mods.ctrl or mods.logo) return native.SHORTCUT_NONE;
    return switch (sym) {
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => if (mods.shift) native.SHORTCUT_PREVIOUS else native.SHORTCUT_NEXT,
        c.XKB_KEY_F4 => if (!mods.shift) native.SHORTCUT_CLOSE else native.SHORTCUT_NONE,
        else => native.SHORTCUT_NONE,
    };
}

test "native shortcut mapping honors configured actions, noop and unsupported modes without fallback" {
    const t = std.testing;
    try t.expectEqual(native.SHORTCUT_NONE, configured(null, true, true));
    try t.expectEqual(native.SHORTCUT_NOOP, configured(.noop, true, true));
    try t.expectEqual(native.SHORTCUT_NEXT, configured(.focus_next, true, true));
    try t.expectEqual(native.SHORTCUT_PREVIOUS, configured(.focus_prev, true, true));
    try t.expectEqual(native.SHORTCUT_CLOSE, configured(.close_window, true, true));
    try t.expectEqual(native.SHORTCUT_START, configured(.toggle_start_menu, true, true));
    try t.expectEqual(native.SHORTCUT_POWER, configured(.toggle_power_menu, true, true));
    try t.expectEqual(native.SHORTCUT_MAXIMIZE, configured(.toggle_maximize, true, true));
    try t.expectEqual(native.SHORTCUT_FULLSCREEN, configured(.toggle_fullscreen, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.{ .workspace = 2 }, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.lock_screen, false, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.record_screen, true, false));
    try t.expectEqual(native.SHORTCUT_NEXT, fallback(.{ .alt = true }, c.XKB_KEY_Tab, true, true));
    try t.expectEqual(native.SHORTCUT_PREVIOUS, fallback(.{ .alt = true, .shift = true }, c.XKB_KEY_ISO_Left_Tab, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, fallback(.{ .alt = true, .logo = true }, c.XKB_KEY_F4, true, true));
    try t.expectEqual(native.SHORTCUT_START, fallback(.{ .logo = true }, c.XKB_KEY_space, true, true));
}
