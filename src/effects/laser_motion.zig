//! When the laser projection's beam moves (`laser.zig` draws it): the scan-in
//! opening's reveal, and the passes at rest, a scan line across the surface
//! and/or a dot tracing its outline. Pure: settings in, a `laser.Pass` out.
const std = @import("std");
const types = @import("config").types;
const CompositorConfig = @import("config").loader.CompositorConfig;
const laser = @import("laser.zig");

pub const Settings = struct {
    motion: types.ProjectionMotion = .periodic,
    style: types.ProjectionMotionStyle = .scan,
    /// From one pass to the next; `always`: one full round trip.
    period_ms: u32 = 5000,

    pub fn from(config: CompositorConfig) Settings {
        return .{
            .motion = config.projection_motion,
            .style = config.projection_motion_style,
            .period_ms = @intFromFloat(std.math.clamp(config.projection_motion_period, 1, 20) * 1000),
        };
    }
};

/// A pass now and then, or the one after opening, takes half the period
/// (never under `min_pass_ms`), so a slow setting moves slowly.
pub const min_pass_ms: u32 = 900;

pub fn passLength(settings: Settings) u32 {
    return switch (settings.motion) {
        .always => settings.period_ms,
        else => @min(settings.period_ms, @max(min_pass_ms, settings.period_ms / 2)),
    };
}

/// The pass `since_open_ms` after the surface finished opening (negative:
/// still opening, no pass), for a trigger on `edge`.
pub fn passAt(settings: Settings, since_open_ms: i64, edge: laser.Edge) laser.Pass {
    if (settings.motion == .off or since_open_ms < 0) return .{};
    const length: i64 = passLength(settings);
    const period: i64 = @max(1, settings.period_ms);
    const into: i64 = switch (settings.motion) {
        .off => unreachable,
        .open_close => if (since_open_ms < length) since_open_ms else return .{},
        .periodic => blk: {
            const cycle = @mod(since_open_ms, period);
            break :blk if (cycle < length) cycle else return .{};
        },
        .always => @mod(since_open_ms, period),
    };
    const progress: f32 = @as(f32, @floatFromInt(into)) / @as(f32, @floatFromInt(@max(1, length)));
    // Fade intermittent passes and traces. Continuous scan-only motion
    // returns to its starting edge, so it needs no cycle-boundary fade.
    const strength = std.math.clamp(@sin(std.math.pi * progress) * 4, 0, 1);
    const scan = settings.style == .scan or settings.style == .both;
    const trace = settings.style == .trace or settings.style == .both;
    const scan_depth = @abs(2 * progress - 1);
    return .{
        // Sweep away from the trigger and back.
        .scan = if (scan) scan_depth else null,
        .trace = if (trace) @mod(laser.traceStart(edge) + progress, 1) else null,
        .strength = if (settings.motion == .always and settings.style == .scan) 1 else strength,
    };
}

/// The bright edge of a scan-in reveal: a scan line on the far edge of what
/// shows so far, strong while it moves and gone when the surface settles.
pub fn revealPass(progress: f32) laser.Pass {
    const p = std.math.clamp(progress, 0, 1);
    return .{ .scan = 0, .strength = 1 - p * p * p * p };
}

test "passes: off, one after opening, now and then, back to back" {
    const edge: laser.Edge = .bottom;
    try std.testing.expectEqual(@as(?f32, null), passAt(.{ .motion = .off }, 100, edge).scan);
    try std.testing.expectEqual(@as(?f32, null), passAt(.{}, -1, edge).scan);
    // Now and then, 5 s apart: a 2.5 s pass, then rest.
    const periodic: Settings = .{ .period_ms = 5000 };
    try std.testing.expectEqual(@as(u32, 2500), passLength(periodic));
    const mid = passAt(periodic, 1250, edge);
    try std.testing.expectApproxEqAbs(@as(f32, 0), mid.scan.?, 0.001);
    try std.testing.expectEqual(@as(f32, 1), mid.strength);
    try std.testing.expectEqual(@as(?f32, null), passAt(periodic, 3000, edge).scan);
    try std.testing.expect(passAt(periodic, 5000 + 1250, edge).scan != null);
    // Only after opening: once.
    const once: Settings = .{ .motion = .open_close, .period_ms = 2000 };
    try std.testing.expect(passAt(once, 500, edge).scan != null);
    try std.testing.expectEqual(@as(?f32, null), passAt(once, 2000 + 500, edge).scan);
    // Always: one round trip per period, without fading.
    const always: Settings = .{ .motion = .always, .period_ms = 10000 };
    try std.testing.expectApproxEqAbs(@as(f32, 1), passAt(always, 0, edge).scan.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), passAt(always, 2500, edge).scan.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), passAt(always, 5000, edge).scan.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), passAt(always, 7500, edge).scan.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), passAt(always, 10000, edge).scan.?, 0.001);
    for ([_]i64{ 0, 2500, 5000, 7500, 9999, 10000 }) |ms| {
        try std.testing.expectEqual(@as(f32, 1), passAt(always, ms, edge).strength);
    }
}

test "styles: scan, trace from the far side's middle, both" {
    const trace = passAt(.{ .style = .trace }, 0, .bottom);
    try std.testing.expectEqual(@as(?f32, null), trace.scan);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), trace.trace.?, 0.001);
    const top = passAt(.{ .style = .trace }, 0, .top);
    try std.testing.expectApproxEqAbs(@as(f32, 0.625), top.trace.?, 0.001);
    const both = passAt(.{ .style = .both }, 100, .bottom);
    try std.testing.expect(both.scan != null and both.trace != null);
}

test "a slow setting moves slowly, a fast one keeps a minimum pass" {
    try std.testing.expectEqual(@as(u32, 5000), passLength(.{ .period_ms = 10000 }));
    try std.testing.expectEqual(@as(u32, 1000), passLength(.{ .period_ms = 2000 }));
    try std.testing.expectEqual(@as(u32, 900), passLength(.{ .period_ms = 1000 }));
    try std.testing.expectEqual(@as(u32, 10000), passLength(.{ .motion = .always, .period_ms = 10000 }));
}

test "the reveal's edge fades out as the surface settles" {
    try std.testing.expectEqual(@as(f32, 1), revealPass(0).strength);
    try std.testing.expectEqual(@as(f32, 0), revealPass(1).strength);
    try std.testing.expectEqual(@as(?f32, 0), revealPass(0.5).scan);
}
