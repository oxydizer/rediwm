//! Which HDR state carries from a desktop session to the greeter, so logging
//! in need not switch the signal. Pure, so the decisions are unit-tested;
//! `hdr.zig` feeds it and `login_appearance.zig` stores what it publishes.
//!
//! The session publishes evidence, not intent: an output is listed only
//! after the session saw it commit the HDR10 signal, with the display mode
//! and monitor that took it. The greeter turns HDR on only for the same
//! connector, monitor and mode: HDR acceptance is mode-dependent, and the
//! greeter picks its mode from its own configuration.

const std = @import("std");
const output_config = @import("config").output_config;
const OutputConfig = @import("config").loader.OutputConfig;

/// One published output: the session committed HDR10 on it in this mode.
pub const OutputHdr = struct {
    name: []const u8,
    /// `identity` of the monitor's make, model and serial.
    identity: u64,
    width: i32,
    height: i32,
    refresh_mhz: i32,
    sdr_white: f32,
};

/// What the session saw an output carry after a successful commit.
pub const Observed = struct {
    on: bool,
    identity: u64,
    width: i32,
    height: i32,
    refresh_mhz: i32,
};

/// An output as the greeter (or the session) sees it now.
pub const Facts = struct {
    name: []const u8,
    identity: u64,
    width: i32,
    height: i32,
    refresh_mhz: i32,
};

pub const Setting = struct {
    mode: output_config.Hdr = .off,
    sdr_white: f32 = output_config.sdr_white_default,
};

/// Ties evidence to the monitor, not just the connector it was plugged into.
pub fn identity(make: []const u8, model: []const u8, serial: []const u8) u64 {
    var hash = std.hash.Fnv1a_64.init();
    for ([_][]const u8{ make, model, serial }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    return hash.final();
}

/// The greeter's setting for an output, given the shown account's published
/// list: on only where that account's session committed the signal on this
/// monitor in this exact mode. Anything else, including an unlisted
/// connector, is off: the list is the account's whole answer.
pub fn greeterSetting(published: []const OutputHdr, now: Facts) Setting {
    for (published) |entry| {
        if (!std.mem.eql(u8, entry.name, now.name)) continue;
        if (entry.identity != now.identity or entry.width != now.width or
            entry.height != now.height or entry.refresh_mhz != now.refresh_mhz) return .{};
        return .{ .mode = .on, .sdr_white = entry.sdr_white };
    }
    return .{};
}

/// Records what a successful commit left the output carrying. Outputs that
/// are blanked, powered off by a client or disabled are not evidence: those
/// switch the signal off for a while without changing the preference.
/// True when the evidence changed and should be republished.
pub fn observe(evidence: *?Observed, lit: bool, now: Observed) bool {
    if (!lit) return false;
    if (evidence.*) |seen| if (std.meta.eql(seen, now)) return false;
    evidence.* = now;
    return true;
}

pub const Present = struct {
    name: []const u8,
    evidence: ?Observed,
};

/// The list to publish: for each connected output, its evidence; for each
/// connector without evidence yet (not connected, or nothing committed this
/// session), what the previous publication said. Only connectors still set
/// to `hdr = "on"` are listed, at their configured white level. Names and
/// carried entries are borrowed, not copied.
pub fn collect(a: std.mem.Allocator, present: []const Present, carried: []const OutputHdr, configs: []const OutputConfig) ![]OutputHdr {
    var list: std.ArrayList(OutputHdr) = .empty;
    errdefer list.deinit(a);
    for (present) |output| {
        const seen = output.evidence orelse continue;
        const white = intent(configs, output.name) orelse continue;
        if (!seen.on) continue;
        try list.append(a, .{ .name = output.name, .identity = seen.identity, .width = seen.width, .height = seen.height, .refresh_mhz = seen.refresh_mhz, .sdr_white = white });
    }
    carry: for (carried) |entry| {
        for (present) |output| if (output.evidence != null and std.mem.eql(u8, output.name, entry.name)) continue :carry;
        const white = intent(configs, entry.name) orelse continue;
        var kept = entry;
        kept.sdr_white = white;
        try list.append(a, kept);
    }
    return list.toOwnedSlice(a);
}

/// The configured white level of a connector set to `hdr = "on"`, else null.
fn intent(configs: []const OutputConfig, name: []const u8) ?f32 {
    for (configs) |config| {
        if (std.mem.eql(u8, config.name, name)) return if (config.hdr == .on) config.sdr_white else null;
    }
    return null;
}

const monitor = identity("Dell Inc.", "AW3225QF", "ABC123");
const uhd: Facts = .{ .name = "DP-1", .identity = monitor, .width = 3840, .height = 2160, .refresh_mhz = 239991 };
const published_uhd = [_]OutputHdr{.{ .name = "DP-1", .identity = monitor, .width = 3840, .height = 2160, .refresh_mhz = 239991, .sdr_white = 240 }};

test "the greeter turns HDR on only for the published connector, monitor and mode" {
    const on = greeterSetting(&published_uhd, uhd);
    try std.testing.expectEqual(output_config.Hdr.on, on.mode);
    try std.testing.expectEqual(@as(f32, 240), on.sdr_white);

    // Unlisted connector, an empty list, another monitor, another mode.
    var other_connector = uhd;
    other_connector.name = "HDMI-A-1";
    try std.testing.expectEqual(Setting{}, greeterSetting(&published_uhd, other_connector));
    try std.testing.expectEqual(Setting{}, greeterSetting(&.{}, uhd));
    var swapped = uhd;
    swapped.identity = identity("LG", "27GR95QE", "XYZ");
    try std.testing.expectEqual(Setting{}, greeterSetting(&published_uhd, swapped));
    inline for (.{ "width", "height", "refresh_mhz" }) |field| {
        var mode = uhd;
        @field(mode, field) -= 1;
        try std.testing.expectEqual(Setting{}, greeterSetting(&published_uhd, mode));
    }
}

test "identity separates fields" {
    try std.testing.expect(identity("ab", "c", "") != identity("a", "bc", ""));
}

test "evidence follows lit commits and ignores blanking" {
    var evidence: ?Observed = null;
    const hdr_on: Observed = .{ .on = true, .identity = monitor, .width = 3840, .height = 2160, .refresh_mhz = 239991 };
    try std.testing.expect(observe(&evidence, true, hdr_on));
    try std.testing.expect(!observe(&evidence, true, hdr_on));
    // Idle blanking or a client turning the output off drops the signal: no change.
    var dark = hdr_on;
    dark.on = false;
    try std.testing.expect(!observe(&evidence, false, dark));
    try std.testing.expectEqual(hdr_on, evidence.?);
    // A refusal (SDR while lit) and a mode change are evidence.
    try std.testing.expect(observe(&evidence, true, dark));
    var moved = hdr_on;
    moved.refresh_mhz = 59997;
    try std.testing.expect(observe(&evidence, true, moved));
    try std.testing.expectEqual(moved, evidence.?);
}

test "publication lists committed HDR still set on, and carries unobserved connectors" {
    const a = std.testing.allocator;
    const configs = [_]OutputConfig{
        .{ .name = "DP-1", .hdr = .on, .sdr_white = 300 },
        .{ .name = "DP-2", .hdr = .on },
        .{ .name = "DP-3", .hdr = .on },
        .{ .name = "HDMI-A-1", .hdr = .off },
    };
    const seen_on: Observed = .{ .on = true, .identity = monitor, .width = 3840, .height = 2160, .refresh_mhz = 239991 };
    var refused = seen_on;
    refused.on = false;
    const present = [_]Present{
        .{ .name = "DP-1", .evidence = seen_on }, // committed: listed at the configured white
        .{ .name = "DP-2", .evidence = refused }, // driver refused: not listed, old entry dropped
        .{ .name = "DP-3", .evidence = null }, // nothing committed yet: previous entry stands
        .{ .name = "HDMI-A-1", .evidence = seen_on }, // set off since: not listed
    };
    const carried = [_]OutputHdr{
        .{ .name = "DP-2", .identity = monitor, .width = 1, .height = 1, .refresh_mhz = 1, .sdr_white = 203 },
        .{ .name = "DP-3", .identity = monitor, .width = 2, .height = 2, .refresh_mhz = 2, .sdr_white = 203 },
        .{ .name = "DP-4", .identity = monitor, .width = 3, .height = 3, .refresh_mhz = 3, .sdr_white = 203 }, // unplugged, no config: dropped
    };
    const list = try collect(a, &present, &carried, &configs);
    defer a.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("DP-1", list[0].name);
    try std.testing.expectEqual(@as(f32, 300), list[0].sdr_white);
    try std.testing.expectEqual(@as(i32, 3840), list[0].width);
    try std.testing.expectEqualStrings("DP-3", list[1].name);
    try std.testing.expectEqual(@as(i32, 2), list[1].width);
}
