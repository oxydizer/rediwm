//! The native shell supports only actions backed by its real implementations.
//! An explicitly loaded configuration never falls through to hard-coded keys.
const std = @import("std");
const native = @import("c_native");
const c = @import("c_gfx");
const keybinds = @import("config").keybinds;

pub fn configured(action: ?keybinds.Action, auth: bool, recorder: bool) c_int {
    return switch (keybinds.routes.resolve(action orelse return native.SHORTCUT_NONE)) {
        .noop => native.SHORTCUT_NOOP,
        .launch => |launch| switch (launch) {
            .spawn => native.SHORTCUT_SPAWN,
            .custom => native.SHORTCUT_CUSTOM_COMMAND,
            .monitor => native.SHORTCUT_MONITOR,
        },
        .workspace => |id| workspaceCode(id, false),
        .move_to_workspace => |id| workspaceCode(id, true),
        .workspace_cycle => |cycle| if (cycle == .next) native.SHORTCUT_WORKSPACE_NEXT else native.SHORTCUT_WORKSPACE_PREV,
        .desktop_mode => native.SHORTCUT_LAYOUT_MODE,
        .tiling => |tiling| switch (tiling) {
            .toggle_floating => native.SHORTCUT_LAYOUT_FLOAT,
            .toggle_workspace_tiling => native.SHORTCUT_LAYOUT_WORKSPACE,
            .toggle_split => native.SHORTCUT_LAYOUT_ROTATE,
            .swap_left => native.SHORTCUT_LAYOUT_SWAP_LEFT,
            .swap_right => native.SHORTCUT_LAYOUT_SWAP_RIGHT,
            .swap_up => native.SHORTCUT_LAYOUT_SWAP_UP,
            .swap_down => native.SHORTCUT_LAYOUT_SWAP_DOWN,
            .resize_split_left => native.SHORTCUT_LAYOUT_RESIZE_LEFT,
            .resize_split_right => native.SHORTCUT_LAYOUT_RESIZE_RIGHT,
            .resize_split_up => native.SHORTCUT_LAYOUT_RESIZE_UP,
            .resize_split_down => native.SHORTCUT_LAYOUT_RESIZE_DOWN,
            .consume_left => native.SHORTCUT_SCROLL_CONSUME_LEFT,
            .consume_right => native.SHORTCUT_SCROLL_CONSUME_RIGHT,
            .cycle_column_width => native.SHORTCUT_SCROLL_CYCLE_WIDTH,
            .always_float_app, .always_tile_app, .forget_app_floating => native.SHORTCUT_NONE,
        },
        .window => |window| switch (window) {
            .close => native.SHORTCUT_CLOSE,
            .maximize => native.SHORTCUT_MAXIMIZE,
            .fullscreen => native.SHORTCUT_FULLSCREEN,
            .tile => |dir| switch (dir) {
                .left => native.SHORTCUT_TILE_LEFT,
                .right => native.SHORTCUT_TILE_RIGHT,
                .up => native.SHORTCUT_TILE_UP,
                .down => native.SHORTCUT_TILE_DOWN,
            },
            .focus => |focus| switch (focus) {
                .cycle => |cycle| if (cycle == .next) native.SHORTCUT_NEXT else native.SHORTCUT_PREVIOUS,
                .direction => |dir| switch (dir) {
                    .left => native.SHORTCUT_FOCUS_LEFT,
                    .right => native.SHORTCUT_FOCUS_RIGHT,
                    .up => native.SHORTCUT_FOCUS_UP,
                    .down => native.SHORTCUT_FOCUS_DOWN,
                },
            },
            .grid, .depth, .zoom => native.SHORTCUT_NONE,
        },
        .shell => |shell| switch (shell) {
            .launcher => native.SHORTCUT_START,
            .power => native.SHORTCUT_POWER,
            .emoji => native.SHORTCUT_EMOJI,
            .clipboard, .overview, .panorama => native.SHORTCUT_NONE,
        },
        .session => |session| switch (session) {
            .lock => if (auth) native.SHORTCUT_LOCK else native.SHORTCUT_NONE,
            .logout, .poweroff, .reboot, .suspend_normal, .poweroff_auto, .reboot_auto, .suspend_auto, .restart_shell => native.SHORTCUT_NONE,
        },
        .capture => |capture| switch (capture) {
            .region => native.SHORTCUT_SCREENSHOT_REGION,
            .output => native.SHORTCUT_SCREENSHOT_OUTPUT,
            .record => if (recorder) native.SHORTCUT_RECORD_SCREEN else native.SHORTCUT_NONE,
        },
        // These service actions retain their separate admission path in
        // native_desktop_services; they are not seat shortcut codes.
        .camera => |camera| switch (camera) {
            .zoom => |zoom| switch (zoom) {
                .inward => native.SHORTCUT_CAMERA_ZOOM_IN,
                .outward => native.SHORTCUT_CAMERA_ZOOM_OUT,
                .reset => native.SHORTCUT_CAMERA_RESET,
            },
            .pan => |dir| switch (dir) {
                .left => native.SHORTCUT_CAMERA_PAN_LEFT,
                .right => native.SHORTCUT_CAMERA_PAN_RIGHT,
                .up => native.SHORTCUT_CAMERA_PAN_UP,
                .down => native.SHORTCUT_CAMERA_PAN_DOWN,
            },
        },
        .hardware, .power_profile, .input_source, .layout_snapshot, .undo, .restore_shortcuts => native.SHORTCUT_NONE,
    };
}

fn workspaceCode(id: u8, move: bool) c_int {
    if (id == 0 or id > native.NATIVE_WORKSPACE_COUNT) return native.SHORTCUT_NONE;
    return (if (move) native.SHORTCUT_WORKSPACE_MOVE_BASE else native.SHORTCUT_WORKSPACE_SELECT_BASE) + @as(c_int, id) - 1;
}

pub fn isWorkspace(action: c_int) bool {
    return action == native.SHORTCUT_WORKSPACE_NEXT or action == native.SHORTCUT_WORKSPACE_PREV or
        (action >= native.SHORTCUT_WORKSPACE_SELECT_BASE and action < native.SHORTCUT_WORKSPACE_SELECT_BASE + native.NATIVE_WORKSPACE_COUNT) or
        (action >= native.SHORTCUT_WORKSPACE_MOVE_BASE and action < native.SHORTCUT_WORKSPACE_MOVE_BASE + native.NATIVE_WORKSPACE_COUNT);
}

pub fn fallbackLaunch(mods: keybinds.ModifierMask, sym: u32) ?keybinds.Action {
    if (mods.logo and !mods.ctrl and !mods.alt and !mods.shift) return switch (sym) {
        c.XKB_KEY_t => .{ .spawn = "default-terminal" },
        c.XKB_KEY_e => .{ .spawn = "default-file-manager" },
        else => null,
    };
    if (mods.ctrl and mods.alt and !mods.logo and !mods.shift and sym == c.XKB_KEY_Delete) return .open_system_monitor;
    return null;
}

pub fn fallback(mods: keybinds.ModifierMask, sym: u32, auth: bool, recorder: bool) c_int {
    if (fallbackLaunch(mods, sym)) |action| return configured(action, auth, recorder);
    if (mods.logo and !mods.ctrl and !mods.alt and sym >= c.XKB_KEY_0 and sym <= c.XKB_KEY_9) {
        return workspaceCode(if (sym == c.XKB_KEY_0) 10 else @intCast(sym - c.XKB_KEY_0), mods.shift);
    }
    if (mods.logo and mods.shift and !mods.alt and !mods.ctrl and (sym == c.XKB_KEY_w or sym == c.XKB_KEY_W)) return native.SHORTCUT_LAYOUT_MODE;
    if (mods.logo and mods.ctrl and !mods.alt and !mods.shift and (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V)) return native.SHORTCUT_LAYOUT_FLOAT;
    if (mods.logo and mods.shift and !mods.alt and !mods.ctrl and sym == c.XKB_KEY_space) return native.SHORTCUT_LAYOUT_WORKSPACE;
    if (mods.logo and !mods.shift and !mods.alt and !mods.ctrl and sym == c.XKB_KEY_j) return native.SHORTCUT_LAYOUT_ROTATE;
    if (mods.logo and !mods.alt and mods.shift != mods.ctrl) {
        return switch (sym) {
            c.XKB_KEY_Left => if (mods.shift) native.SHORTCUT_TILE_LEFT else native.SHORTCUT_FOCUS_LEFT,
            c.XKB_KEY_Right => if (mods.shift) native.SHORTCUT_TILE_RIGHT else native.SHORTCUT_FOCUS_RIGHT,
            c.XKB_KEY_Up => if (mods.shift) native.SHORTCUT_TILE_UP else native.SHORTCUT_FOCUS_UP,
            c.XKB_KEY_Down => if (mods.shift) native.SHORTCUT_TILE_DOWN else native.SHORTCUT_FOCUS_DOWN,
            else => native.SHORTCUT_NONE,
        };
    }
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
    try t.expectEqual(native.SHORTCUT_SPAWN, configured(.{ .spawn = "default-terminal" }, true, true));
    try t.expectEqual(native.SHORTCUT_CUSTOM_COMMAND, configured(.{ .custom_command = "command-1" }, true, true));
    try t.expectEqual(native.SHORTCUT_MONITOR, configured(.open_system_monitor, true, true));
    try t.expectEqual(native.SHORTCUT_SPAWN, fallback(.{ .logo = true }, c.XKB_KEY_t, true, true));
    try t.expectEqual(native.SHORTCUT_MONITOR, fallback(.{ .ctrl = true, .alt = true }, c.XKB_KEY_Delete, true, true));
    try t.expectEqual(native.SHORTCUT_NEXT, configured(.focus_next, true, true));
    try t.expectEqual(native.SHORTCUT_PREVIOUS, configured(.focus_prev, true, true));
    try t.expectEqual(native.SHORTCUT_CLOSE, configured(.close_window, true, true));
    try t.expectEqual(native.SHORTCUT_START, configured(.toggle_start_menu, true, true));
    try t.expectEqual(native.SHORTCUT_POWER, configured(.toggle_power_menu, true, true));
    try t.expectEqual(native.SHORTCUT_MAXIMIZE, configured(.toggle_maximize, true, true));
    try t.expectEqual(native.SHORTCUT_FULLSCREEN, configured(.toggle_fullscreen, true, true));
    try t.expectEqual(native.SHORTCUT_TILE_LEFT, configured(.tile_left, true, true));
    try t.expectEqual(native.SHORTCUT_FOCUS_DOWN, configured(.focus_down, true, true));
    try t.expectEqual(native.SHORTCUT_TILE_UP, fallback(.{ .logo = true, .shift = true }, c.XKB_KEY_Up, true, true));
    try t.expectEqual(native.SHORTCUT_FOCUS_RIGHT, fallback(.{ .logo = true, .ctrl = true }, c.XKB_KEY_Right, true, true));
    try t.expectEqual(@as(c_int, native.SHORTCUT_WORKSPACE_SELECT_BASE + 1), configured(.{ .workspace = 2 }, true, true));
    try t.expectEqual(@as(c_int, native.SHORTCUT_WORKSPACE_MOVE_BASE + 31), configured(.{ .move_to_workspace = 32 }, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.{ .workspace = 33 }, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.{ .workspace = 0 }, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_MODE, configured(.toggle_desktop_mode, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_ROTATE, configured(.toggle_split, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_SWAP_LEFT, configured(.swap_left, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_RESIZE_DOWN, configured(.resize_split_down, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_WORKSPACE, configured(.toggle_workspace_tiling, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_FLOAT, configured(.toggle_floating, true, true));
    try t.expectEqual(native.SHORTCUT_LAYOUT_MODE, fallback(.{ .logo = true, .shift = true }, c.XKB_KEY_W, true, true));
    try t.expectEqual(native.SHORTCUT_WORKSPACE_NEXT, configured(.workspace_next, true, true));
    try t.expect(isWorkspace(fallback(.{ .logo = true, .shift = true }, c.XKB_KEY_0, true, true)));
    try t.expect(!isWorkspace(native.SHORTCUT_NOOP));
    try t.expectEqual(@as(u32, @import("config").workspace_layout.workspace_count), @as(u32, native.NATIVE_WORKSPACE_COUNT));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.lock_screen, false, true));
    try t.expectEqual(native.SHORTCUT_NONE, configured(.record_screen, true, false));
    try t.expectEqual(native.SHORTCUT_NEXT, fallback(.{ .alt = true }, c.XKB_KEY_Tab, true, true));
    try t.expectEqual(native.SHORTCUT_PREVIOUS, fallback(.{ .alt = true, .shift = true }, c.XKB_KEY_ISO_Left_Tab, true, true));
    try t.expectEqual(native.SHORTCUT_NONE, fallback(.{ .alt = true, .logo = true }, c.XKB_KEY_F4, true, true));
    try t.expectEqual(native.SHORTCUT_START, fallback(.{ .logo = true }, c.XKB_KEY_space, true, true));
}

// Reference mapper from 3ea1a23d with the additional Scrolling and Canvas actions.
fn legacyConfigured(action: ?keybinds.Action, auth: bool, recorder: bool) c_int {
    return switch (action orelse return native.SHORTCUT_NONE) {
        .noop => native.SHORTCUT_NOOP,
        .spawn => native.SHORTCUT_SPAWN,
        .custom_command => native.SHORTCUT_CUSTOM_COMMAND,
        .open_system_monitor => native.SHORTCUT_MONITOR,
        .workspace => |id| workspaceCode(id, false),
        .move_to_workspace => |id| workspaceCode(id, true),
        .workspace_next => native.SHORTCUT_WORKSPACE_NEXT,
        .workspace_prev => native.SHORTCUT_WORKSPACE_PREV,
        .focus_next => native.SHORTCUT_NEXT,
        .focus_prev => native.SHORTCUT_PREVIOUS,
        .close_window => native.SHORTCUT_CLOSE,
        .toggle_desktop_mode => native.SHORTCUT_LAYOUT_MODE,
        .toggle_floating => native.SHORTCUT_LAYOUT_FLOAT,
        .toggle_workspace_tiling => native.SHORTCUT_LAYOUT_WORKSPACE,
        .toggle_split => native.SHORTCUT_LAYOUT_ROTATE,
        .swap_left => native.SHORTCUT_LAYOUT_SWAP_LEFT,
        .swap_right => native.SHORTCUT_LAYOUT_SWAP_RIGHT,
        .swap_up => native.SHORTCUT_LAYOUT_SWAP_UP,
        .swap_down => native.SHORTCUT_LAYOUT_SWAP_DOWN,
        .resize_split_left => native.SHORTCUT_LAYOUT_RESIZE_LEFT,
        .resize_split_right => native.SHORTCUT_LAYOUT_RESIZE_RIGHT,
        .resize_split_up => native.SHORTCUT_LAYOUT_RESIZE_UP,
        .resize_split_down => native.SHORTCUT_LAYOUT_RESIZE_DOWN,
        .pan_left => native.SHORTCUT_CAMERA_PAN_LEFT,
        .pan_right => native.SHORTCUT_CAMERA_PAN_RIGHT,
        .pan_up => native.SHORTCUT_CAMERA_PAN_UP,
        .pan_down => native.SHORTCUT_CAMERA_PAN_DOWN,
        .camera_zoom_in => native.SHORTCUT_CAMERA_ZOOM_IN,
        .camera_zoom_out => native.SHORTCUT_CAMERA_ZOOM_OUT,
        .camera_zoom_reset => native.SHORTCUT_CAMERA_RESET,
        .consume_left => native.SHORTCUT_SCROLL_CONSUME_LEFT,
        .consume_right => native.SHORTCUT_SCROLL_CONSUME_RIGHT,
        .cycle_column_width => native.SHORTCUT_SCROLL_CYCLE_WIDTH,
        .toggle_maximize => native.SHORTCUT_MAXIMIZE,
        .toggle_fullscreen => native.SHORTCUT_FULLSCREEN,
        .tile_left => native.SHORTCUT_TILE_LEFT,
        .tile_right => native.SHORTCUT_TILE_RIGHT,
        .tile_up => native.SHORTCUT_TILE_UP,
        .tile_down => native.SHORTCUT_TILE_DOWN,
        .focus_left => native.SHORTCUT_FOCUS_LEFT,
        .focus_right => native.SHORTCUT_FOCUS_RIGHT,
        .focus_up => native.SHORTCUT_FOCUS_UP,
        .focus_down => native.SHORTCUT_FOCUS_DOWN,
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

test "native shortcut mapping equals the reference seat code for every action and capability combination" {
    const t = std.testing;
    inline for (@typeInfo(keybinds.Action).@"union".field_names) |field| {
        const T = @FieldType(keybinds.Action, field);
        for ([_]bool{ false, true }) |auth| {
            for ([_]bool{ false, true }) |recorder| {
                if (T == u8) {
                    for (0..256) |id| {
                        const action = @unionInit(keybinds.Action, field, @as(u8, @intCast(id)));
                        try t.expectEqual(legacyConfigured(action, auth, recorder), configured(action, auth, recorder));
                    }
                } else {
                    const action = @unionInit(keybinds.Action, field, switch (T) {
                        void => {},
                        []const u8 => "custom value",
                        else => @compileError("add a shortcut test payload"),
                    });
                    try t.expectEqual(legacyConfigured(action, auth, recorder), configured(action, auth, recorder));
                }
            }
        }
    }
    for ([_]bool{ false, true }) |auth| for ([_]bool{ false, true }) |recorder|
        try t.expectEqual(legacyConfigured(null, auth, recorder), configured(null, auth, recorder));
}

test "native shortcut mapping covers 50 seat codes and nine separate service routes" {
    const t = std.testing;
    var seat: usize = 0;
    var service: usize = 0;
    var unsupported: usize = 0;
    inline for (@typeInfo(keybinds.Action).@"union".field_names) |field| {
        const action = @unionInit(keybinds.Action, field, switch (@FieldType(keybinds.Action, field)) {
            void => {},
            u8 => 1,
            []const u8 => "command-1",
            else => @compileError("add an action fixture"),
        });
        const mapped = configured(action, true, true);
        switch (keybinds.routes.resolve(action)) {
            .hardware, .input_source, .power_profile => {
                try t.expectEqual(native.SHORTCUT_NONE, mapped);
                service += 1;
            },
            else => if (mapped == native.SHORTCUT_NONE) {
                unsupported += 1;
            } else {
                seat += 1;
            },
        }
    }
    try t.expectEqual(@as(usize, 50), seat);
    try t.expectEqual(@as(usize, 9), service);
    try t.expectEqual(@as(usize, 23), unsupported);
}
