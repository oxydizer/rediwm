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

/// When the surface came to rest open: its opening and its outline tracing
/// have both finished; passes are timed from here. Null while either still
/// runs or the surface heads closed. The later of the two end times, never
/// after `now_ms`, so the result does not depend on when a frame lands.
pub fn restingSince(surface: laser.Motion, outline: laser.Motion, now_ms: i64) ?i64 {
    if (surface.to != 1 or outline.to != 1) return null;
    if (!surface.settled(now_ms) or !outline.settled(now_ms)) return null;
    return @min(now_ms, @max(surface.endMs(), outline.endMs()));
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

test "passes wait for the opening and the outline tracing, whichever ends later" {
    // Opening 0 to 200 ms; the outline traces from 600 to 1600 ms.
    var surface: laser.Motion = .{};
    surface.retarget(0, 1, 200);
    var outline: laser.Motion = .{};
    outline.retarget(600, 1, 1000);
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 100));
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 300));
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 1599));
    // The same answer however late the frame lands.
    try std.testing.expectEqual(@as(?i64, 1600), restingSince(surface, outline, 1600));
    try std.testing.expectEqual(@as(?i64, 1600), restingSince(surface, outline, 2417));
    // A slow opening that outlasts the outline sets the time instead.
    var slow: laser.Motion = .{};
    slow.retarget(0, 1, 2000);
    try std.testing.expectEqual(@as(?i64, 2000), restingSince(slow, outline, 3000));
}

test "a short one-time scan runs in full after the outline finishes" {
    const once: Settings = .{ .motion = .open_close, .period_ms = 1800 };
    const length = passLength(once);
    try std.testing.expectEqual(@as(u32, 900), length);
    var surface: laser.Motion = .{};
    surface.retarget(0, 1, 225);
    var outline: laser.Motion = .{};
    outline.retarget(625, 1, 1000);
    // Timed from the opening alone, the pass would be over before the
    // outline finished tracing.
    const outline_done: i64 = 1625;
    try std.testing.expect(outline_done - surface.endMs() > length);
    const since = restingSince(surface, outline, outline_done).?;
    const pass = passAt(once, outline_done + length / 2 - since, .bottom);
    try std.testing.expectEqual(@as(f32, 1), pass.strength);
    try std.testing.expectApproxEqAbs(@as(f32, 0), pass.scan.?, 0.001);
    try std.testing.expectEqual(@as(?f32, null), passAt(once, outline_done + length - since, .bottom).scan);
}

test "closing and reopening start the timing over" {
    var surface: laser.Motion = .{};
    surface.retarget(0, 1, 200);
    var outline: laser.Motion = .{};
    outline.retarget(600, 1, 1000);
    try std.testing.expect(restingSince(surface, outline, 2000) != null);
    surface.retarget(2000, 0, 200);
    outline.retarget(2000, 0, 200);
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 2100));
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 5000));
    // Reopened halfway through closing: both run back up from there.
    surface.retarget(2100, 1, 200);
    outline.retarget(2100, 1, 1000);
    try std.testing.expectEqual(@as(?i64, null), restingSince(surface, outline, 2200));
    try std.testing.expectEqual(@as(?i64, 2600), restingSince(surface, outline, 2600));
}

test "reduced motion rests at once" {
    // Zero durations jump, even when the outline was due to start later.
    var surface: laser.Motion = .{};
    surface.retarget(0, 1, 0);
    var outline: laser.Motion = .{};
    outline.retarget(400, 1, 0);
    try std.testing.expectEqual(@as(?i64, 0), restingSince(surface, outline, 0));
}
