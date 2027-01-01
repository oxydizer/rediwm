//! Backend-neutral shortcut vocabulary and semantic routes. Input admission,
//! lock/grab ownership, scheduling and actual service availability remain
//! responsibilities of the dispatcher. Resolving a route never executes it.
const std = @import("std");

pub const TilingAction = enum { toggle_floating, toggle_split, toggle_workspace_tiling, swap_left, swap_right, swap_up, swap_down, resize_split_left, resize_split_right, resize_split_up, resize_split_down, consume_left, consume_right, cycle_column_width, always_float_app, always_tile_app, forget_app_floating };

pub const Action = union(enum) {
    toggle_floating,
    toggle_split,
    toggle_workspace_tiling,
    swap_left,
    swap_right,
    swap_up,
    swap_down,
    resize_split_left,
    resize_split_right,
    resize_split_up,
    resize_split_down,
    /// Scrolling: a window alone in its column joins the column on that side;
    /// one sharing a column leaves it for a column of its own (niri's
    /// consume-or-expel).
    consume_left,
    consume_right,
    /// Scrolling: the focused column's next preset width.
    cycle_column_width,
    /// Save a choice for the focused window's app: its windows open floating
    /// (or tiled) from now on. `forget_app_floating` removes the choice.
    always_float_app,
    always_tile_app,
    forget_app_floating,
    noop,
    workspace: u8,
    move_to_workspace: u8,
    workspace_next,
    workspace_prev,
    /// Switch between the stacking and tiled modes used last,
    /// saved to `desktop_mode`. Both presets carry it, so the same key always
    /// switches back.
    toggle_desktop_mode,
    toggle_power_menu,
    volume_up,
    volume_down,
    volume_mute,
    mic_mute,
    brightness_up,
    brightness_down,
    power_profile_cycle,
    /// The next or previous keyboard layout or input method (`input_sources.zig`).
    input_source_next,
    input_source_prev,
    spawn: []const u8,
    close_window,
    /// The window grid over the window under the pointer, or the focused one.
    open_window_grid,
    toggle_fullscreen,
    toggle_maximize,
    /// Half/quarter-screen tiles, stepped per `snap.step`.
    tile_left,
    tile_right,
    tile_up,
    tile_down,
    toggle_start_menu,
    toggle_clipboard,
    toggle_emoji,
    open_system_monitor,
    set_depth: u8,
    zoom_in,
    zoom_out,
    zoom_reset,
    toggle_overview,
    toggle_panorama,
    /// Hides every window in view, or brings back what it hid.
    show_desktop,
    camera_zoom_in,
    camera_zoom_out,
    camera_zoom_reset,
    pan_left,
    pan_right,
    pan_up,
    pan_down,
    focus_next,
    focus_prev,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    lock_screen,
    quit,
    poweroff,
    reboot,
    @"suspend",
    poweroff_auto,
    reboot_auto,
    suspend_auto,
    restart_shell,
    screenshot_region,
    screenshot_output,
    record_screen,
    save_layout: []const u8,
    restore_layout: []const u8,
    undo,
    /// Takes bindings back from a client inhibiting shortcuts; otherwise
    /// the key reaches clients.
    restore_shortcuts,
    custom_command: []const u8,
};

pub const Cycle = enum { next, previous };
pub const Step = enum { increase, decrease };
pub const Direction = enum { left, right, up, down };
pub const Zoom = enum { inward, outward, reset };
pub const Audio = enum { volume_up, volume_down, volume_mute, mic_mute };
pub const Hardware = union(enum) { audio: Audio, brightness: Step };
pub const Focus = union(enum) { cycle: Cycle, direction: Direction };
pub const Launch = union(enum) { spawn: []const u8, custom: []const u8, monitor };
pub const Window = union(enum) {
    close,
    grid,
    fullscreen,
    maximize,
    tile: Direction,
    focus: Focus,
    depth: u8,
    zoom: Zoom,
};
pub const Shell = enum { launcher, clipboard, emoji, power, overview, panorama, desktop };
pub const Camera = union(enum) { zoom: Zoom, pan: Direction };
pub const Session = enum { lock, logout, poweroff, reboot, suspend_normal, poweroff_auto, reboot_auto, suspend_auto, restart_shell };
pub const Capture = enum { region, output, record };
pub const LayoutSnapshot = union(enum) { save: []const u8, restore: []const u8 };

pub const Route = union(enum) {
    tiling: TilingAction,
    noop,
    workspace: u8,
    move_to_workspace: u8,
    workspace_cycle: Cycle,
    desktop_mode,
    shell: Shell,
    hardware: Hardware,
    power_profile,
    input_source: Cycle,
    launch: Launch,
    window: Window,
    camera: Camera,
    session: Session,
    capture: Capture,
    layout_snapshot: LayoutSnapshot,
    undo,
    restore_shortcuts,
};

/// Adapt a semantic direction/audio tag to an existing backend enum by
/// spelling, not ordinal. Missing destination cases are compile errors.
pub fn namedEnum(comptime Destination: type, value: anytype) Destination {
    return switch (value) {
        inline else => |tag| @field(Destination, @tagName(tag)),
    };
}

/// All serialized actions have one semantic route. An unsupported route
/// remains unsupported until a backend has a real implementation.
pub fn resolve(action: Action) Route {
    return switch (action) {
        inline .toggle_floating, .toggle_split, .toggle_workspace_tiling, .swap_left, .swap_right, .swap_up, .swap_down, .resize_split_left, .resize_split_right, .resize_split_up, .resize_split_down, .consume_left, .consume_right, .cycle_column_width, .always_float_app, .always_tile_app, .forget_app_floating => |_, tag| .{ .tiling = @field(TilingAction, @tagName(tag)) },
        .noop => .noop,
        .workspace => |id| .{ .workspace = id },
        .move_to_workspace => |id| .{ .move_to_workspace = id },
        .workspace_next => .{ .workspace_cycle = .next },
        .workspace_prev => .{ .workspace_cycle = .previous },
        .toggle_desktop_mode => .desktop_mode,
        .toggle_power_menu => .{ .shell = .power },
        inline .volume_up, .volume_down, .volume_mute, .mic_mute => |_, tag| .{ .hardware = .{ .audio = @field(Audio, @tagName(tag)) } },
        .brightness_up => .{ .hardware = .{ .brightness = .increase } },
        .brightness_down => .{ .hardware = .{ .brightness = .decrease } },
        .power_profile_cycle => .power_profile,
        .input_source_next => .{ .input_source = .next },
        .input_source_prev => .{ .input_source = .previous },
        .spawn => |cmd| .{ .launch = .{ .spawn = cmd } },
        .custom_command => |id| .{ .launch = .{ .custom = id } },
        .open_system_monitor => .{ .launch = .monitor },
        .close_window => .{ .window = .close },
        .open_window_grid => .{ .window = .grid },
        .toggle_fullscreen => .{ .window = .fullscreen },
        .toggle_maximize => .{ .window = .maximize },
        .tile_left => .{ .window = .{ .tile = .left } },
        .tile_right => .{ .window = .{ .tile = .right } },
        .tile_up => .{ .window = .{ .tile = .up } },
        .tile_down => .{ .window = .{ .tile = .down } },
        .toggle_start_menu => .{ .shell = .launcher },
        .toggle_clipboard => .{ .shell = .clipboard },
        .toggle_emoji => .{ .shell = .emoji },
        .set_depth => |band| .{ .window = .{ .depth = band } },
        .zoom_in => .{ .window = .{ .zoom = .inward } },
        .zoom_out => .{ .window = .{ .zoom = .outward } },
        .zoom_reset => .{ .window = .{ .zoom = .reset } },
        .toggle_overview => .{ .shell = .overview },
        .toggle_panorama => .{ .shell = .panorama },
        .show_desktop => .{ .shell = .desktop },
        .camera_zoom_in => .{ .camera = .{ .zoom = .inward } },
        .camera_zoom_out => .{ .camera = .{ .zoom = .outward } },
        .camera_zoom_reset => .{ .camera = .{ .zoom = .reset } },
        .pan_left => .{ .camera = .{ .pan = .left } },
        .pan_right => .{ .camera = .{ .pan = .right } },
        .pan_up => .{ .camera = .{ .pan = .up } },
        .pan_down => .{ .camera = .{ .pan = .down } },
        .focus_next => .{ .window = .{ .focus = .{ .cycle = .next } } },
        .focus_prev => .{ .window = .{ .focus = .{ .cycle = .previous } } },
        .focus_left => .{ .window = .{ .focus = .{ .direction = .left } } },
        .focus_right => .{ .window = .{ .focus = .{ .direction = .right } } },
        .focus_up => .{ .window = .{ .focus = .{ .direction = .up } } },
        .focus_down => .{ .window = .{ .focus = .{ .direction = .down } } },
        .lock_screen => .{ .session = .lock },
        .quit => .{ .session = .logout },
        .poweroff => .{ .session = .poweroff },
        .reboot => .{ .session = .reboot },
        .@"suspend" => .{ .session = .suspend_normal },
        .poweroff_auto => .{ .session = .poweroff_auto },
        .reboot_auto => .{ .session = .reboot_auto },
        .suspend_auto => .{ .session = .suspend_auto },
        .restart_shell => .{ .session = .restart_shell },
        .screenshot_region => .{ .capture = .region },
        .screenshot_output => .{ .capture = .output },
        .record_screen => .{ .capture = .record },
        .save_layout => |name| .{ .layout_snapshot = .{ .save = name } },
        .restore_layout => |name| .{ .layout_snapshot = .{ .restore = name } },
        .undo => .undo,
        .restore_shortcuts => .restore_shortcuts,
    };
}

pub fn isHardware(action: Action) bool {
    return resolve(action) == .hardware;
}

/// The existing lock-screen exception is layout cycling only; dispatchers
/// must still use their own layout-only authorization path.
pub fn worksWhileLocked(action: Action) bool {
    return switch (resolve(action)) {
        .hardware, .input_source => true,
        else => false,
    };
}

pub fn repeats(action: Action) bool {
    return switch (resolve(action)) {
        .hardware => |hardware| switch (hardware) {
            .brightness => true,
            .audio => |audio| audio == .volume_up or audio == .volume_down,
        },
        else => false,
    };
}

// Independent inverse of the installed dispatch's semantic routes. This is
// only a test oracle, not a second production registry. It preserves all
// payloads, distinct directions, and normal/automatic session operations.
fn installedAction(route: Route) Action {
    return switch (route) {
        .tiling => |action| switch (action) {
            inline else => |tag| @unionInit(Action, @tagName(tag), {}),
        },
        .noop => .noop,
        .workspace => |id| .{ .workspace = id },
        .move_to_workspace => |id| .{ .move_to_workspace = id },
        .workspace_cycle => |cycle| if (cycle == .next) .workspace_next else .workspace_prev,
        .desktop_mode => .toggle_desktop_mode,
        .shell => |shell| switch (shell) {
            .launcher => .toggle_start_menu,
            .clipboard => .toggle_clipboard,
            .emoji => .toggle_emoji,
            .power => .toggle_power_menu,
            .overview => .toggle_overview,
            .panorama => .toggle_panorama,
            .desktop => .show_desktop,
        },
        .hardware => |hardware| switch (hardware) {
            .audio => |audio| switch (audio) {
                .volume_up => .volume_up,
                .volume_down => .volume_down,
                .volume_mute => .volume_mute,
                .mic_mute => .mic_mute,
            },
            .brightness => |step| if (step == .increase) .brightness_up else .brightness_down,
        },
        .power_profile => .power_profile_cycle,
        .input_source => |cycle| if (cycle == .next) .input_source_next else .input_source_prev,
        .launch => |launch| switch (launch) {
            .spawn => |cmd| .{ .spawn = cmd },
            .custom => |id| .{ .custom_command = id },
            .monitor => .open_system_monitor,
        },
        .window => |window| switch (window) {
            .close => .close_window,
            .grid => .open_window_grid,
            .fullscreen => .toggle_fullscreen,
            .maximize => .toggle_maximize,
            .tile => |dir| switch (dir) {
                .left => .tile_left,
                .right => .tile_right,
                .up => .tile_up,
                .down => .tile_down,
            },
            .focus => |focus| switch (focus) {
                .cycle => |cycle| if (cycle == .next) .focus_next else .focus_prev,
                .direction => |dir| switch (dir) {
                    .left => .focus_left,
                    .right => .focus_right,
                    .up => .focus_up,
                    .down => .focus_down,
                },
            },
            .depth => |band| .{ .set_depth = band },
            .zoom => |zoom| switch (zoom) {
                .inward => .zoom_in,
                .outward => .zoom_out,
                .reset => .zoom_reset,
            },
        },
        .camera => |camera| switch (camera) {
            .zoom => |zoom| switch (zoom) {
                .inward => .camera_zoom_in,
                .outward => .camera_zoom_out,
                .reset => .camera_zoom_reset,
            },
            .pan => |dir| switch (dir) {
                .left => .pan_left,
                .right => .pan_right,
                .up => .pan_up,
                .down => .pan_down,
            },
        },
        .session => |session| switch (session) {
            .lock => .lock_screen,
            .logout => .quit,
            .poweroff => .poweroff,
            .reboot => .reboot,
            .suspend_normal => .@"suspend",
            .poweroff_auto => .poweroff_auto,
            .reboot_auto => .reboot_auto,
            .suspend_auto => .suspend_auto,
            .restart_shell => .restart_shell,
        },
        .capture => |capture| switch (capture) {
            .region => .screenshot_region,
            .output => .screenshot_output,
            .record => .record_screen,
        },
        .layout_snapshot => |snapshot| switch (snapshot) {
            .save => |name| .{ .save_layout = name },
            .restore => |name| .{ .restore_layout = name },
        },
        .undo => .undo,
        .restore_shortcuts => .restore_shortcuts,
    };
}

fn installedHardware(action: Action) bool {
    return switch (action) {
        .volume_up, .volume_down, .volume_mute, .mic_mute, .brightness_up, .brightness_down => true,
        else => false,
    };
}

fn installedRepeat(action: Action) bool {
    return switch (action) {
        .volume_up, .volume_down, .brightness_up, .brightness_down => true,
        else => false,
    };
}

fn expectInstalled(action: Action) !void {
    const t = std.testing;
    try t.expectEqualDeep(action, installedAction(resolve(action)));
    try t.expectEqual(installedHardware(action), isHardware(action));
    try t.expectEqual(installedHardware(action) or action == .input_source_next or action == .input_source_prev, worksWhileLocked(action));
    try t.expectEqual(installedRepeat(action), repeats(action));
}

test "shared shortcut route preserves all 83 installed action variants and policy predicates" {
    const t = std.testing;
    const fields = @typeInfo(Action).@"union".field_names;
    try t.expectEqual(@as(usize, 83), fields.len);
    inline for (fields) |field| {
        const T = @FieldType(Action, field);
        switch (T) {
            void => try expectInstalled(@unionInit(Action, field, {})),
            u8 => for (0..256) |n| try expectInstalled(@unionInit(Action, field, @as(u8, @intCast(n)))),
            []const u8 => for ([_][]const u8{ "", "command-1", "a name with spaces" }) |text|
                try expectInstalled(@unionInit(Action, field, text)),
            else => @compileError("add an action fixture for " ++ field),
        }
    }
}

test "shared shortcut route adapts directions and audio by spelling even when ordinals differ" {
    const t = std.testing;
    const OtherDirection = enum { down, up, right, left };
    const OtherAudio = enum { mic_mute, volume_down, volume_mute, volume_up };
    try t.expectEqual(OtherDirection.left, namedEnum(OtherDirection, Direction.left));
    try t.expectEqual(OtherDirection.down, namedEnum(OtherDirection, Direction.down));
    try t.expectEqual(OtherAudio.mic_mute, namedEnum(OtherAudio, Audio.mic_mute));
    try t.expectEqual(OtherAudio.volume_up, namedEnum(OtherAudio, Audio.volume_up));
}
