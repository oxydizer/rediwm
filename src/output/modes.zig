//! Output configuration lookups: transform, scale and display mode.

const std = @import("std");
const Output = @import("../Output.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const output_transform = @import("config").output_transform;
const Choice = @import("../output_modes.zig").Choice;
const hdr_login = @import("hdr_login.zig");

fn accountOutput(server: *Server, out: *wlr.Output) ?hdr_login.LoginOutput {
    const published = server.greeter_outputs orelse return null;
    const monitor = @import("hdr.zig").identity(out);
    return hdr_login.monitorSetting(published, std.mem.span(out.name), monitor);
}

pub fn configured(server: *Server, out: *wlr.Output) ?@import("config").loader.OutputConfig {
    for (server.config.outputs) |config| {
        if (std.mem.eql(u8, config.name, std.mem.span(out.name))) return config;
    }
    return null;
}

pub fn configuredTransform(server: *Server, out: *wlr.Output) output_transform.Transform {
    return (configured(server, out) orelse return .normal).transform;
}

pub fn wlTransform(transform: output_transform.Transform) wl.Output.Transform {
    return switch (transform) {
        .normal => .normal,
        .@"90" => .@"90",
        .@"180" => .@"180",
        .@"270" => .@"270",
        .flipped => .flipped,
        .flipped_90 => .flipped_90,
        .flipped_180 => .flipped_180,
        .flipped_270 => .flipped_270,
    };
}

pub fn configuredScale(server: *Server, out: *wlr.Output) f32 {
    return scaleForDimensions(server, out, out.width, out.height, out.refresh);
}

pub fn scaleForMode(server: *Server, out: *wlr.Output, mode: ?*wlr.Output.Mode) f32 {
    const chosen = mode orelse return configuredScale(server, out);
    return scaleForDimensions(server, out, chosen.width, chosen.height, chosen.refresh);
}

pub fn scaleForDimensions(server: *Server, out: *wlr.Output, width: i32, height: i32, refresh: i32) f32 {
    if (server.scale_override) |scale| return scale;
    if (accountOutput(server, out)) |entry| {
        if (entry.width == width and entry.height == height and entry.refresh_mhz == refresh) {
            if (entry.scale) |scale| return scale;
        }
    }
    for (server.config.outputs) |config| {
        if (std.mem.eql(u8, config.name, std.mem.span(out.name))) {
            if (config.scale) |scale| return scale;
            break;
        }
    }
    return automaticScale(server, out, width, height);
}

pub fn automaticScale(server: *Server, out: *wlr.Output, width: i32, height: i32) f32 {
    if (server.scale_override) |scale| return scale;
    // Nested outputs describe a host window, not necessarily a physical panel.
    if (!out.isDrm()) return 1;
    return @import("../output_scale.zig").calculate(
        width,
        height,
        out.phys_width,
        out.phys_height,
    );
}

/// Resolve advertised modes first, then standard lower-resolution candidates.
pub fn configuredMode(server: *Server, out: *wlr.Output) ?Choice {
    // An account file cannot supply arbitrary timings. Resolve its mode
    // through the same advertised and standard choices as Settings.
    if (accountOutput(server, out)) |entry| {
        if (entry.scale != null) {
            if (resolveDisplayMode(out, entry.width, entry.height, entry.refresh_mhz)) |mode| return mode;
        }
    }
    for (server.config.outputs) |config| {
        if (!std.mem.eql(u8, config.name, std.mem.span(out.name))) continue;
        const width = config.width orelse continue;
        const height = config.height orelse continue;
        if (resolveDisplayMode(out, width, height, config.refresh_mhz)) |mode| return mode;
        break;
    }
    // Switching to an account with no matching snapshot must undo the
    // preceding account's mode even when greeter.toml has no mode of its own.
    if (server.greeter_mode and out.isDrm()) {
        if (out.preferredMode() orelse out.modes.first()) |preferred| return Choice.fromMode(preferred);
    }
    return null;
}

pub fn resolveDisplayMode(out: *wlr.Output, width: i32, height: i32, refresh: ?i32) ?Choice {
    var best: ?*wlr.Output.Mode = null;
    var iterator = out.modes.iterator(.forward);
    while (iterator.next()) |mode| {
        if (mode.width != width or mode.height != height) continue;
        if (refresh) |rate| {
            if (mode.refresh == rate) return Choice.fromMode(mode);
        } else if (best == null or mode.refresh > best.?.refresh) best = mode;
    }
    if (best) |mode| return Choice.fromMode(mode);
    return @import("../output_modes.zig").customChoice(out, width, height, refresh);
}
