//! Config field rules: the per-section rule tables and the value parsers behind them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const title_rail = @import("ui").widgets.title_rail;
const theme_mod = @import("ui").theme;
const types = @import("types.zig");
const window_rules = @import("window_rules.zig");
const output_transform = @import("output_transform.zig");
const output_config = @import("output_config.zig");
const schedule_mod = @import("schedule.zig");
const NightLightConfig = schedule_mod.NightLightConfig;
const AccelProfile = types.AccelProfile;
const max_zoom_steps = @import("loader.zig").max_zoom_steps;
const drag_scale_min = @import("loader.zig").drag_scale_min;
const drag_scale_max = @import("loader.zig").drag_scale_max;
const InputConfig = @import("loader.zig").InputConfig;
const RegionConfig = @import("loader.zig").RegionConfig;
const TaskbarItems = @import("loader.zig").TaskbarItems;
const dock_height_min = @import("loader.zig").dock_height_min;
const dock_height_max = @import("loader.zig").dock_height_max;
const dock_hover_zoom_max = @import("loader.zig").dock_hover_zoom_max;
const CompositorConfig = @import("loader.zig").CompositorConfig;
const DesktopMode = @import("loader.zig").DesktopMode;
const OutputConfig = @import("loader.zig").OutputConfig;
const PolkitConfig = @import("loader.zig").PolkitConfig;
const IdleConfig = @import("loader.zig").IdleConfig;
const NotificationsConfig = @import("loader.zig").NotificationsConfig;
const DesktopConfig = @import("loader.zig").DesktopConfig;
const IpcConfig = @import("loader.zig").IpcConfig;
const NotificationRule = @import("loader.zig").NotificationRule;

pub const FieldRule = union(enum) {
    taskbar_items,
    boolean,
    string,
    string_list,
    json_string_list,
    uint: struct { min: u32, max: u32 },
    int: struct { min: i32 = std.math.minInt(i32), max: i32 = std.math.maxInt(i32) },
    float: struct { min: f32, max: f32, exclusive_min: bool = false },
    output_scale,
    output_transform,
    zoom_steps,
    column_widths,
    accel_profile,
    accel_point,
    /// A bare or quoted enum tag name.
    enumeration,
    derived,
};

// EnumFieldStruct requires a rule for every field, including derived fields
// that must never become independently configurable.
pub const input_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(InputConfig), FieldRule, null) = .{
    .xkb_layout = .string,
    .xkb_variant = .string,
    .xkb_options = .string,
    .xkb_model = .string,
    .xkb_labels = .string,
    .natural_scroll = .boolean,
    .pointer_speed = .{ .float = .{ .min = -1, .max = 1 } },
    .pointer_speed_touchpad = .{ .float = .{ .min = -1, .max = 1 } },
    .accel_profile = .accel_profile,
    .accel_p1 = .accel_point,
    .accel_p2 = .accel_point,
    .accel_max_speed = .{ .float = .{ .min = 0.0, .max = 10_000.0, .exclusive_min = true } },
    .pan_speed = .{ .float = .{ .min = 1.0, .max = 4.0 } },
    .canvas_three_finger_pan = .boolean,
    .canvas_pinch_zoom = .boolean,
    .titlebar_scroll_window_actions = .boolean,
    .pan_modifier = .enumeration,
    .middle_button_pan = .boolean,
    .wheel_acceleration = .{ .float = .{ .min = 0.0, .max = 4.0 } },
    .wheel_acceleration_max = .{ .float = .{ .min = 1.0, .max = 20.0 } },
    .wheel_acceleration_exclude = .string_list,
    .smooth_scroll = .boolean,
    .smooth_scroll_exclude = .string_list,
    .wheel_debounce_ms = .{ .uint = .{ .min = 0, .max = 200 } },
    .left_handed = .boolean,
    .tap_to_click = .boolean,
    .tap_drag = .boolean,
    .click_lock = .boolean,
    .tap_button_map = .enumeration,
    .tap_drag_fingers = .enumeration,
    .disable_while_typing = .boolean,
    .disable_while_typing_touchpad = .boolean,
    .strict_disable_while_typing = .boolean,
    .key_repeat_delay = .{ .uint = .{ .min = 1, .max = 5000 } },
    .key_repeat_rate = .{ .uint = .{ .min = 1, .max = 200 } },
    .cursor_theme = .string,
    .hyprcursor_theme = .string,
    .cursor_size = .{ .uint = .{ .min = 1, .max = 256 } },
    // 0 is meaningful for all three (blink off / never time out / no glide),
    // so these ranges start there rather than at 1.
    .caret_blink_ms = .{ .uint = .{ .min = 0, .max = 10_000 } },
    .caret_blink_timeout = .{ .uint = .{ .min = 0, .max = 3600 } },
    .caret_motion_ms = .{ .uint = .{ .min = 0, .max = 2000 } },
};

pub const input_device_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(@import("input_device.zig").Record), FieldRule, null) = .{
    .id = .string,
    .pointer_speed = input_rules.pointer_speed,
    .natural_scroll = input_rules.natural_scroll,
    .left_handed = input_rules.left_handed,
    .tap_to_click = input_rules.tap_to_click,
    .tap_drag = input_rules.tap_drag,
    .click_lock = input_rules.click_lock,
    .tap_button_map = input_rules.tap_button_map,
    .tap_drag_fingers = input_rules.tap_drag_fingers,
    .disable_while_typing = input_rules.disable_while_typing,
    .output = .string,
};

pub const region_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(RegionConfig), FieldRule, null) = .{
    .timezone = .string,
    .language = .string,
    .formats = .string,
    .clock_24h = .boolean,
    .clock_show_seconds = .boolean,
    .clock_show_day = .boolean,
    .clock_date_position = .enumeration,
    .first_day_of_week = .enumeration,
};

pub const compositor_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(CompositorConfig), FieldRule, null) = .{
    .desktop_mode = .enumeration,
    .workspace_window_chrome = .boolean,
    .other_app_chrome = .enumeration,
    .titlebar_visibility = .enumeration,
    .panorama_angle = .{ .uint = .{ .min = 0, .max = 100 } },
    .panorama_width = .{ .uint = .{ .min = 12, .max = 30 } },
    .panorama_peripheral_height = .{ .uint = .{ .min = 0, .max = 100 } },
    .panorama_height = .{ .uint = .{ .min = 50, .max = 100 } },
    .panorama_zoom = .{ .uint = .{ .min = 60, .max = 125 } },
    .panorama_peripheral_zoom = .{ .uint = .{ .min = 60, .max = 125 } },
    .floating_apps = .json_string_list,
    .dock_enabled = .boolean,
    .dock_position = .enumeration,
    .dock_height = .{ .uint = .{ .min = dock_height_min, .max = dock_height_max } },
    .dock_hover_zoom = .{ .float = .{ .min = 1, .max = dock_hover_zoom_max } },
    .dock_auto_hide = .boolean,
    .dock_opacity = .{ .float = .{ .min = 0, .max = 1 } },
    .dock_active_highlight = .boolean,
    .dock_show_trash = .boolean,
    .dock_hidden_shortcuts = .json_string_list,
    .dock_pinned_apps = .json_string_list,
    .taskbar_items = .taskbar_items,
    .taskbar_position = .enumeration,
    .taskbar_icons_only = .boolean,
    .taskbar_auto_hide = .boolean,
    .desktop_mode_cube = .boolean,
    .taskbar_alignment = .enumeration,
    .icon_theme = .string,
    .default_file_manager = .string,
    .default_terminal = .string,
    .focus_follows_mouse = .boolean,
    .clipboard_history = .boolean,
    .canvas_columns = .{ .uint = .{ .min = 1, .max = 10 } },
    .canvas_rows = .{ .uint = .{ .min = 1, .max = 10 } },
    .desktop_switch_ms = .{ .uint = .{ .min = 100, .max = 3000 } },
    .desktop_icons_fixed = .boolean,
    .mini_map_enabled = .boolean,
    .mini_map_position = .enumeration,
    .mini_map_hide_ms = .{ .uint = .{ .min = 500, .max = 10000 } },
    .canvas_width = .{ .uint = .{ .min = 1, .max = 100_000 } },
    .canvas_height = .{ .uint = .{ .min = 1, .max = 100_000 } },
    .zoom_steps = .zoom_steps,
    .zoom_step_count = .derived,
    .zoom_percents = .derived,
    .canvas_scroll_grid = .boolean,
    .canvas_edge_scroll_speed = .enumeration,
    .camera_zoom_min = .{ .float = .{ .min = 0, .max = 8, .exclusive_min = true } },
    .camera_zoom_max = .{ .float = .{ .min = 0, .max = 8, .exclusive_min = true } },
    .focus_zoom = .enumeration,
    .title_rail_width = .{ .int = .{ .min = title_rail.min_width, .max = title_rail.max_width } },
    .window_gap = .{ .uint = .{ .min = 0, .max = 512 } },
    .scroll_column_widths = .column_widths,
    .scroll_column_width_count = .derived,
    .scroll_column_width = .{ .float = .{ .min = 0.05, .max = 1 } },
    .scroll_center = .enumeration,
    .snap_to_edges = .boolean,
    .drag_feedback = .boolean,
    .drag_scale = .{ .float = .{ .min = drag_scale_min, .max = drag_scale_max } },
    .dodge_file_drags = .boolean,
    .files_single_click_open = .boolean,
    .files_audio_player = .boolean,
    .files_folders_first = .boolean,
    .files_auto_folder_sizes = .boolean,
    .screenshot_save_to_disk = .boolean,
    .dialog_button_order = .enumeration,
    .window_controls = .enumeration,
    .window_grid = .boolean,
    .window_grid_flick = .boolean,
    .inactive_opacity = .{ .float = .{ .min = 0, .max = 1 } },
    .terminal_opacity = .{ .float = .{ .min = 0, .max = 1 } },
    .inactive_dim = .boolean,
    .inactive_dim_amount = .{ .float = .{ .min = 0, .max = 0.5 } },
    .switcher_style = .enumeration,
    .switcher_opacity = .{ .float = .{ .min = 0, .max = 1 } },
    .switcher_circle_bg = .boolean,
    .taskbar_previews = .boolean,
    .popup_projection = .boolean,
    .start_projection = .boolean,
    .preview_size = .enumeration,
    .projection_surface_opacity = .{ .float = .{ .min = 0.55, .max = 0.92 } },
    .projection_beams = .boolean,
    .projection_beam_intensity = .{ .float = .{ .min = 0.08, .max = 1 } },
    .projection_haze = .{ .float = .{ .min = 0, .max = 1 } },
    .projection_drift_speed = .{ .float = .{ .min = 0.2, .max = 2 } },
    .projection_duration_ms = .{ .uint = .{ .min = 140, .max = 360 } },
    .projection_sheen = .boolean,
    .projection_blur = .{ .float = .{ .min = 0, .max = 32 } },
    .projection_opening = .enumeration,
    .projection_outline_trace = .boolean,
    .text_field_focus_trace = .boolean,
    .button_underglow_enabled = .boolean,
    .button_underglow_style = .enumeration,
    .projection_motion = .enumeration,
    .projection_motion_style = .enumeration,
    .projection_motion_period = .{ .float = .{ .min = 1, .max = 20 } },
    .projection_widget_focus = .boolean,
    .popup_material_enabled = .boolean,
    .taskbar_material_enabled = .boolean,
    .taskbar_material = .enumeration,
    .taskbar_material_intensity = .{ .float = .{ .min = 0, .max = 1 } },
    .popup_material = .enumeration,
    .popup_material_intensity = .{ .float = .{ .min = 0, .max = 1 } },
    .popup_material_animated = .boolean,
    .ghost_trails = .boolean,
    .window_cloth = .boolean,
    .liquid_collisions = .boolean,
    .underwater = .boolean,
    .crt_power_on = .boolean,
    .crt_shutdown = .boolean,
    .open_smoke = .boolean,
    .close_smoke = .boolean,
    .smoke_color = .enumeration,
    .move_smoke = .boolean,
    .move_smoke_color = .enumeration,
    .smoke_body_size = .{ .float = .{ .min = 0.25, .max = 1 } },
    .smoke_follow_ms = .{ .float = .{ .min = 25, .max = 300 } },
    .smoke_trail_ms = .{ .float = .{ .min = 150, .max = 1500 } },
    .smoke_reform_ms = .{ .float = .{ .min = 150, .max = 1500 } },
    .border_radius = .{ .uint = .{ .min = 0, .max = 128 } },
    .renderer = .enumeration,
    .allow_tearing = .boolean,
    .late_render = .boolean,
    .late_render_margin_ms = .{ .float = .{ .min = 0.5, .max = 8 } },
    .xwayland = .boolean,
    .xwayland_native_scaling = .boolean,
    .xwayland_scale = .{ .float = .{ .min = 0, .max = 4 } },
    .dark_mode = .boolean,
    .follow_app_colors = .boolean,
    .placeholder_delay_ms = .{ .uint = .{ .min = 0, .max = 10_000 } },
    .wallpaper = .string,
    .sound_theme = .string,
    .sound_enabled = .boolean,
    .sound_disabled_events = .json_string_list,
    .lid_close = .enumeration,
    .lock_on_suspend = .boolean,
};

pub const idle_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(IdleConfig), FieldRule, null) = .{
    .enabled = .boolean,
    .blank_after_seconds = .{ .uint = .{ .min = 0, .max = std.math.maxInt(u32) } },
    .suspend_after_seconds = .{ .uint = .{ .min = 0, .max = std.math.maxInt(u32) } },
};

pub const desktop_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(DesktopConfig), FieldRule, null) = .{
    .enabled = .boolean,
    .show_home = .boolean,
    .show_trash = .boolean,
    .show_mounted_volumes = .boolean,
};

pub const ipc_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(IpcConfig), FieldRule, null) = .{
    .automation = .boolean,
};

pub const output_rules: std.enums.EnumFieldStruct(std.meta.FieldEnum(OutputConfig), FieldRule, null) = .{
    .width = .{ .int = .{ .min = 1 } },
    .height = .{ .int = .{ .min = 1 } },
    .refresh_mhz = .{ .int = .{ .min = 1 } },
    .name = .string,
    .x = .{ .int = .{} },
    .y = .{ .int = .{} },
    .scale = .output_scale,
    .enabled = .boolean,
    .primary = .boolean,
    .transform = .output_transform,
    .adaptive_sync = .enumeration,
    .hdr = .enumeration,
    .sdr_white = .{ .float = .{ .min = output_config.sdr_white_min, .max = output_config.sdr_white_max } },
    .night_light = .boolean,
    .gamma = .{ .float = .{ .min = 0.5, .max = 2.0 } },
    .scroll_direction = .enumeration,
};

/// Describes the values `rule` accepts, for "<field> must be ..." errors.
pub fn ruleHint(comptime rule: FieldRule) []const u8 {
    return switch (rule) {
        .boolean => "a boolean",
        .string => "a quoted string",
        .string_list => "a quoted string or an array of them",
        .json_string_list => "an array of quoted app IDs",
        .uint => |range| std.fmt.comptimePrint("an integer between {d} and {d}", .{ range.min, range.max }),
        .int => |range| if (range.min == 1 and range.max == std.math.maxInt(i32))
            "a positive integer"
        else if (range.min == std.math.minInt(i32) and range.max == std.math.maxInt(i32))
            "an integer"
        else
            std.fmt.comptimePrint("an integer between {d} and {d}", .{ range.min, range.max }),
        .float => |range| std.fmt.comptimePrint("a number between {d} and {d}", .{ range.min, range.max }),
        .output_scale => "a number between 1 and 3, or quoted auto",
        .output_transform => "normal, 90, 180, 270, flipped, flipped_90, flipped_180, or flipped_270",
        .enumeration => "a documented name",
        .column_widths => "an array of numbers from 0.05 to 1",
        .taskbar_items, .zoom_steps, .accel_profile, .accel_point, .derived => "valid",
    };
}

pub fn enumHint(comptime T: type) []const u8 {
    const names = std.meta.fieldNames(if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T);
    var hint: []const u8 = "";
    for (names, 0..) |name, i| {
        const separator = if (i == 0) "" else if (i + 1 == names.len) " or " else ", ";
        hint = hint ++ separator ++ "\"" ++ name ++ "\"";
    }
    return hint;
}

pub fn fieldHint(comptime T: type, comptime rules: anytype, key: []const u8) []const u8 {
    inline for (@typeInfo(T).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, key, field_name)) {
            if (comptime @field(rules, field_name) == .enumeration) return comptime enumHint(@FieldType(T, field_name));
            return comptime ruleHint(@field(rules, field_name));
        }
    }
    return "valid";
}

pub fn applyField(target: anytype, allocator: Allocator, comptime rules: anytype, key: []const u8, value: []const u8) !bool {
    inline for (@typeInfo(@TypeOf(target.*)).@"struct".field_names) |field_name| {
        const rule = comptime @field(rules, field_name);
        if (rule != .derived and std.mem.eql(u8, key, field_name)) {
            switch (comptime rule) {
                .taskbar_items => @field(target, field_name) = try TaskbarItems.parse(value),
                .boolean => @field(target, field_name) = try parseBool(value),
                .string => @field(target, field_name) = try parseString(allocator, value),
                .string_list => @field(target, field_name) = try window_rules.parseStringOrArray(allocator, value),
                .json_string_list => @field(target, field_name) = try std.json.parseFromSliceLeaky([]const []const u8, allocator, value, .{ .allocate = .alloc_always }),
                .uint => |range| @field(target, field_name) = try parseU32Range(value, range.min, range.max),
                .int => |range| @field(target, field_name) = try parseI32Range(value, range.min, range.max),
                .output_scale => @field(target, field_name) = try parseOutputScale(value),
                .output_transform => @field(target, field_name) = try output_transform.parse(value),
                .float => |range| {
                    const Float = if (@typeInfo(@FieldType(@TypeOf(target.*), field_name)) == .optional) @typeInfo(@FieldType(@TypeOf(target.*), field_name)).optional.child else @FieldType(@TypeOf(target.*), field_name);
                    const number = try std.fmt.parseFloat(Float, value);
                    if (!std.math.isFinite(number) or number < range.min or number > range.max or
                        (range.exclusive_min and number == range.min)) return error.InvalidValue;
                    @field(target, field_name) = number;
                },
                .zoom_steps => try parseZoomSteps(target, value),
                .column_widths => try parseColumnWidths(target, value),
                .accel_profile => @field(target, field_name) = try parseAccelProfile(value),
                .accel_point => @field(target, field_name) = try parseVec2(value),
                .enumeration => @field(target, field_name) = try parseEnum(@FieldType(@TypeOf(target.*), field_name), value),
                .derived => unreachable,
            }
            return true;
        }
    }
    return false;
}

pub fn applyInputKey(input: *InputConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    _ = try applyField(input, allocator, input_rules, key, value);
}

pub fn applyCompositorKey(compositor_config: *CompositorConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    _ = try applyField(compositor_config, allocator, compositor_rules, key, value);
    if (compositor_config.xwayland_scale > 0 and compositor_config.xwayland_scale < 1) return error.InvalidValue;
}

pub fn applyPolkitKey(config: *PolkitConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "enable")) {
        config.enable = try parseBool(value);
    } else if (std.mem.eql(u8, key, "helper_socket")) {
        const path = try parseString(allocator, value);
        if (path.len == 0 or path.len >= 108 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidValue;
        config.helper_socket = path;
    } else return error.InvalidField;
}

pub fn applyIdleKey(idle: *IdleConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    // Idle retains its stricter unknown-key policy.
    if (!try applyField(idle, allocator, idle_rules, key, value)) return error.InvalidField;
}

pub fn applyDesktopKey(desktop: *DesktopConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (!try applyField(desktop, allocator, desktop_rules, key, value)) return error.InvalidField;
}

pub fn applyIpcKey(ipc: *IpcConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (!try applyField(ipc, allocator, ipc_rules, key, value)) return error.InvalidField;
}

pub fn applyNightLightKey(night_light_config: *NightLightConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "enabled")) {
        night_light_config.enabled = try parseBool(value);
    } else if (std.mem.eql(u8, key, "schedule")) {
        const str = try parseString(allocator, value);
        if (std.mem.eql(u8, str, "fixed")) {
            night_light_config.schedule = .fixed;
        } else if (std.mem.eql(u8, str, "sun")) {
            night_light_config.schedule = .sun;
        } else if (std.mem.eql(u8, str, "always")) {
            night_light_config.schedule = .always;
        } else {
            return error.InvalidValue;
        }
    } else if (std.mem.eql(u8, key, "temperature")) {
        night_light_config.temperature = @intCast(try parseU32Range(value, 1700, 10000));
    } else if (std.mem.eql(u8, key, "day_temperature")) {
        night_light_config.day_temperature = @intCast(try parseU32Range(value, 1700, 10000));
    } else if (std.mem.eql(u8, key, "start")) {
        const str = try parseString(allocator, value);
        night_light_config.start = try schedule_mod.parseClock(str);
    } else if (std.mem.eql(u8, key, "end")) {
        const str = try parseString(allocator, value);
        night_light_config.end = try schedule_mod.parseClock(str);
    } else if (std.mem.eql(u8, key, "transition_minutes")) {
        night_light_config.transition_minutes = @intCast(try parseU32Range(value, 0, 180));
    } else if (std.mem.eql(u8, key, "latitude")) {
        const lat = try std.fmt.parseFloat(f64, value);
        if (!std.math.isFinite(lat) or lat < -90.0 or lat > 90.0) return error.InvalidValue;
        night_light_config.latitude = lat;
    } else if (std.mem.eql(u8, key, "longitude")) {
        const lon = try std.fmt.parseFloat(f64, value);
        if (!std.math.isFinite(lon) or lon < -180.0 or lon > 180.0) return error.InvalidValue;
        night_light_config.longitude = lon;
    } else {
        return error.InvalidField;
    }
}

pub fn applyNotificationsKey(notifications_config: *NotificationsConfig, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "daemon")) {
        notifications_config.daemon = try parseString(allocator, value);
    } else if (std.mem.eql(u8, key, "dnd")) {
        notifications_config.dnd = try parseBool(value);
    } else if (std.mem.eql(u8, key, "game_dnd")) {
        notifications_config.game_dnd = try parseBool(value);
    } else if (std.mem.eql(u8, key, "default_timeout_ms")) {
        notifications_config.default_timeout_ms = try parseU32Range(value, 0, std.math.maxInt(u32));
    } else {
        return error.InvalidField;
    }
}

pub fn applyNotificationRuleKey(rule: *NotificationRule, allocator: Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "app_name") or std.mem.eql(u8, key, "app_id")) {
        rule.app_name = try window_rules.parseStringOrArray(allocator, value);
    } else if (std.mem.eql(u8, key, "desktop_entry")) {
        rule.desktop_entry = try window_rules.parseStringOrArray(allocator, value);
    } else if (std.mem.eql(u8, key, "mute")) {
        rule.mute = try parseBool(value);
    } else if (std.mem.eql(u8, key, "urgency")) {
        const level = try parseU32Range(value, 0, 2);
        rule.urgency = @intCast(level);
    } else if (std.mem.eql(u8, key, "dnd_bypass")) {
        rule.dnd_bypass = try parseBool(value);
    } else {
        return error.InvalidField;
    }
}

pub fn parseZoomSteps(compositor_config: *CompositorConfig, value: []const u8) !void {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.InvalidValue;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    var count: u8 = 0;
    if (inner.len > 0) {
        var parts = std.mem.splitScalar(u8, inner, ',');
        while (parts.next()) |part| {
            if (count >= max_zoom_steps) return error.InvalidValue;
            const number = try std.fmt.parseFloat(f32, std.mem.trim(u8, part, " \t"));
            if (!std.math.isFinite(number) or number <= 0 or number > 8) return error.InvalidValue;
            compositor_config.zoom_steps[count] = number;
            count += 1;
        }
    }
    if (count == 0) return error.InvalidValue;
    compositor_config.zoom_step_count = count;
}

pub fn parseColumnWidths(compositor_config: *CompositorConfig, value: []const u8) !void {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.InvalidValue;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    var widths: [@import("loader.zig").max_column_widths]f32 = @splat(0);
    var count: u8 = 0;
    var parts = std.mem.splitScalar(u8, inner, ',');
    while (parts.next()) |part| {
        if (std.mem.trim(u8, part, " \t").len == 0 and inner.len == 0) break;
        if (count >= widths.len) return error.InvalidValue;
        const number = try std.fmt.parseFloat(f32, std.mem.trim(u8, part, " \t"));
        if (!std.math.isFinite(number) or number < 0.05 or number > 1) return error.InvalidValue;
        widths[count] = number;
        count += 1;
    }
    if (count == 0) return error.InvalidValue;
    compositor_config.scroll_column_widths = widths;
    compositor_config.scroll_column_width_count = count;
}

pub fn parseEnum(comptime T: type, value: []const u8) !T {
    if (@typeInfo(T) == .optional) return try parseEnum(@typeInfo(T).optional.child, value);
    const trimmed = std.mem.trim(u8, value, " \t");
    const text = if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"')
        trimmed[1 .. trimmed.len - 1]
    else
        trimmed;
    if (T == DesktopMode) return DesktopMode.fromName(text) orelse error.InvalidValue;
    return std.meta.stringToEnum(T, text) orelse error.InvalidValue;
}

pub fn parseAccelProfile(value: []const u8) !AccelProfile {
    const trimmed = std.mem.trim(u8, value, " \t");
    const text = if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"')
        trimmed[1 .. trimmed.len - 1]
    else
        trimmed;
    if (std.mem.eql(u8, text, "bezier")) return .bezier;
    if (std.mem.eql(u8, text, "flat")) return .flat;
    return error.InvalidValue;
}

pub fn parseVec2(value: []const u8) ![2]f32 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.InvalidValue;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    var parts = std.mem.splitScalar(u8, inner, ',');
    const part0 = parts.next() orelse return error.InvalidValue;
    const part1 = parts.next() orelse return error.InvalidValue;
    if (parts.next() != null) return error.InvalidValue;
    const x = std.fmt.parseFloat(f32, std.mem.trim(u8, part0, " \t")) catch return error.InvalidValue;
    const y = std.fmt.parseFloat(f32, std.mem.trim(u8, part1, " \t")) catch return error.InvalidValue;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidValue;
    if (x < 0.0 or x > 1.0) return error.InvalidValue;
    if (y < 0.0 or y > 100.0) return error.InvalidValue;
    return .{ x, y };
}

pub fn parseBool(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return error.InvalidValue;
}

pub fn parseU32Range(value: []const u8, min: u32, max: u32) !u32 {
    const number = try std.fmt.parseInt(u32, value, 10);
    if (number < min or number > max) return error.InvalidValue;
    return number;
}

pub fn parseI32Range(value: []const u8, min: i32, max: i32) !i32 {
    const number = try std.fmt.parseInt(i32, value, 10);
    if (number < min or number > max) return error.InvalidValue;
    return number;
}

/// A scale of 1-3 snapped to the 1/120 steps of wp_fractional_scale, or
/// quoted "auto" (null) for automatic density detection.
pub fn parseOutputScale(value: []const u8) !?f32 {
    if (std.mem.eql(u8, value, "\"auto\"")) return null;
    const scale = try std.fmt.parseFloat(f32, value);
    if (!std.math.isFinite(scale) or scale < 1 or scale > 3) return error.InvalidValue;
    return @round(scale * 120) / 120;
}

pub fn parseString(allocator: Allocator, value: []const u8) ![]const u8 {
    return allocator.dupe(u8, try theme_mod.unquote(value));
}

pub fn unquoteKey(key: []const u8) []const u8 {
    if (key.len >= 2 and key[0] == '"' and key[key.len - 1] == '"') return key[1 .. key.len - 1];
    return key;
}
