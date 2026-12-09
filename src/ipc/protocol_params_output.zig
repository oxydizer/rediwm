//! `set_output_config` parameters, kept apart from `protocol_params.zig`'s
//! action switch.

const std = @import("std");
const output_transform = @import("config").output_transform;
const OutputConfigPatch = @import("protocol_results.zig").OutputConfigPatch;
const ParseError = @import("protocol_parse.zig").ParseError;
const parseI32 = @import("protocol_parse.zig").parseI32;
const parseF64 = @import("protocol_parse.zig").parseF64;
const SplitOutputPatch = @import("protocol.zig").SplitOutputPatch;

pub fn parseSplitOutputParams(allocator: std.mem.Allocator, params: ?std.json.ObjectMap) ParseError!SplitOutputPatch {
    const p = params orelse return error.InvalidRequest;
    const output = p.get("output") orelse return error.InvalidRequest;
    if (output != .string or output.string.len == 0) return error.InvalidRequest;
    var patch = SplitOutputPatch{ .output = try allocator.dupe(u8, output.string) };
    if (p.get("split")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.split = try allocator.dupe(u8, value.string);
    }
    if (p.get("monitor")) |value| patch.monitor = @import("protocol_parse.zig").parseU32(value) catch return error.InvalidRequest;
    if (p.get("layout")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.layout = std.meta.stringToEnum(SplitOutputPatch.LayoutChoice, value.string) orelse return error.InvalidRequest;
    }
    if (p.get("taskbar")) |value| patch.taskbar = try parseSwitch(value);
    if (p.get("dock")) |value| patch.dock = try parseSwitch(value);
    if (p.get("save")) |value| {
        if (value != .bool) return error.InvalidRequest;
        patch.save = value.bool;
    }
    return patch;
}

fn parseSwitch(value: std.json.Value) ParseError!SplitOutputPatch.Switch {
    return switch (value) {
        .bool => |on| if (on) .on else .off,
        .string => |text| std.meta.stringToEnum(SplitOutputPatch.Switch, text) orelse error.InvalidRequest,
        else => error.InvalidRequest,
    };
}

pub fn parseOutputConfigParams(allocator: std.mem.Allocator, params: ?std.json.ObjectMap) ParseError!OutputConfigPatch {
    const object = params orelse return error.InvalidRequest;
    const name = object.get("output") orelse return error.InvalidRequest;
    if (name != .string or name.string.len == 0) return error.InvalidRequest;
    var patch = OutputConfigPatch{ .output = try allocator.dupe(u8, name.string) };
    inline for (.{ "width", "height", "refresh_mhz", "x", "y" }) |field| {
        if (object.get(field)) |value| @field(patch, field) = try parseI32(value);
    }
    if (object.get("scale")) |value| {
        if (value == .string and std.mem.eql(u8, value.string, "auto")) {
            patch.auto_scale = true;
        } else {
            const scale = try parseF64(value);
            if (scale < 1 or scale > 3) return error.InvalidRequest;
            patch.scale = @floatCast(scale);
        }
    }
    if (object.get("position")) |value| {
        if (value != .string or !std.mem.eql(u8, value.string, "auto")) return error.InvalidRequest;
        patch.auto_position = true;
    }
    if (object.get("enabled")) |value| {
        if (value != .bool) return error.InvalidRequest;
        patch.enabled = value.bool;
    }
    if (object.get("primary")) |value| {
        if (value != .bool) return error.InvalidRequest;
        patch.primary = value.bool;
    }
    if (object.get("transform")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.transform = output_transform.parseName(value.string) catch return error.InvalidRequest;
    }
    if (object.get("adaptive_sync")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.adaptive_sync = std.meta.stringToEnum(@import("config").output_config.AdaptiveSync, value.string) orelse return error.InvalidRequest;
    }
    if (object.get("hdr")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.hdr = std.meta.stringToEnum(@import("config").output_config.Hdr, value.string) orelse return error.InvalidRequest;
    }
    if (object.get("sdr_white")) |value| patch.sdr_white = @floatCast(try parseF64(value));
    if (object.get("scroll_direction")) |value| {
        if (value != .string) return error.InvalidRequest;
        patch.scroll_direction = std.meta.stringToEnum(@import("config").output_config.ScrollDirection, value.string) orelse return error.InvalidRequest;
    }
    patch.validate() catch return error.InvalidRequest;
    return patch;
}
