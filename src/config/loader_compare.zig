//! Config comparison: which parts of two configs differ, for hot reload.

const std = @import("std");
const theme_mod = @import("ui").theme;
const Theme = theme_mod.Theme;
const ui_wheel = @import("ui").wheel;
const types = @import("types.zig");
const schedule_mod = @import("schedule.zig");
const NightLightConfig = schedule_mod.NightLightConfig;
const AccelProfile = types.AccelProfile;
const PanModifier = types.PanModifier;
const InputConfig = @import("loader.zig").InputConfig;
const OutputConfig = @import("loader.zig").OutputConfig;
const RegionConfig = @import("loader.zig").RegionConfig;

pub fn outputsLayoutEql(first: []const OutputConfig, second: []const OutputConfig) bool {
    if (first.len != second.len) return false;
    for (first, second) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or left.x != right.x or left.y != right.y or left.scale != right.scale or left.width != right.width or left.height != right.height or left.refresh_mhz != right.refresh_mhz or left.enabled != right.enabled or left.primary != right.primary or left.transform != right.transform) return false;
    }
    return true;
}

pub fn outputsAdaptiveSyncEql(first: []const OutputConfig, second: []const OutputConfig) bool {
    if (first.len != second.len) return false;
    for (first, second) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or left.adaptive_sync != right.adaptive_sync) return false;
    }
    return true;
}

pub fn outputsHdrEql(first: []const OutputConfig, second: []const OutputConfig) bool {
    if (first.len != second.len) return false;
    for (first, second) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or left.hdr != right.hdr or left.sdr_white != right.sdr_white) return false;
    }
    return true;
}

pub fn outputsColorEql(first: []const OutputConfig, second: []const OutputConfig) bool {
    if (first.len != second.len) return false;
    for (first, second) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or left.night_light != right.night_light or left.gamma != right.gamma) return false;
    }
    return true;
}

pub fn outputsEql(first: []const OutputConfig, second: []const OutputConfig) bool {
    return outputsLayoutEql(first, second);
}

pub fn nightLightEql(first: NightLightConfig, second: NightLightConfig) bool {
    return first.enabled == second.enabled and
        first.schedule == second.schedule and
        first.temperature == second.temperature and
        first.day_temperature == second.day_temperature and
        first.start == second.start and
        first.end == second.end and
        first.transition_minutes == second.transition_minutes and
        first.latitude == second.latitude and
        first.longitude == second.longitude;
}

pub fn wheelAccel(cfg: InputConfig) ui_wheel.Accel {
    return .{ .gain = cfg.wheel_acceleration, .max = cfg.wheel_acceleration_max };
}

pub fn inputEql(first: InputConfig, second: InputConfig) bool {
    inline for (@typeInfo(InputConfig).@"struct".field_names) |field_name| {
        const left = @field(first, field_name);
        const right = @field(second, field_name);
        switch (@FieldType(InputConfig, field_name)) {
            []const u8 => if (!std.mem.eql(u8, left, right)) return false,
            []const []const u8 => {
                if (left.len != right.len) return false;
                for (left, right) |first_item, second_item| if (!std.mem.eql(u8, first_item, second_item)) return false;
            },
            bool, u32, f32 => if (left != right) return false,
            AccelProfile, PanModifier, InputConfig.TapButtonMap, InputConfig.TapDragFingers => if (left != right) return false,
            [2]f32 => if (left[0] != right[0] or left[1] != right[1]) return false,
            else => @compileError("no input equality for " ++ field_name),
        }
    }
    return true;
}

pub fn regionEql(first: RegionConfig, second: RegionConfig) bool {
    inline for (@typeInfo(RegionConfig).@"struct".field_names) |field_name| {
        const left = @field(first, field_name);
        const right = @field(second, field_name);
        if (@FieldType(RegionConfig, field_name) == []const u8) {
            if (!std.mem.eql(u8, left, right)) return false;
        } else if (left != right) return false;
    }
    return true;
}

pub fn themeEql(first: Theme, second: Theme) bool {
    inline for (@typeInfo(Theme).@"struct".field_names) |field_name| {
        const left = @field(first, field_name);
        const right = @field(second, field_name);
        if (@FieldType(Theme, field_name) == []const u8) {
            if (!std.mem.eql(u8, left, right)) return false;
        } else if (!std.meta.eql(left, right)) return false;
    }
    return true;
}
