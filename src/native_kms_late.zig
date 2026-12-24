//! Opt-in fixed-refresh, half-period scheduling experiment.
//! The timer never extends an existing deadline and is armed only for dirty
//! work. Integer millisecond rounding is deliberately toward an earlier wake.
const std = @import("std");
const ms = std.time.ns_per_ms;

pub fn delayMs(now: u64, last_vblank: u64, period: u64, last_move: u64) u32 {
    if (now == 0 or last_vblank == 0 or last_move == 0 or last_move > now or
        now - last_move > 100 * ms or period < 2 * ms or period > 50 * ms or
        last_vblank > now +| ms) return 0;
    // Do not extrapolate after idle or a missed flip. Render immediately when
    // the half-period deadline has already passed.
    const deadline = last_vblank +| period / 2;
    if (deadline <= now) return 0;
    return @intCast((deadline - now) / ms);
}

test "hold at most half a refresh, rounding toward an earlier wake" {
    const period = 16_666_667;
    const vblank = 100 * ms;
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank, vblank, period, vblank));
    try std.testing.expectEqual(@as(u32, 4), delayMs(vblank + 4 * ms, vblank, period, vblank));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank + 8 * ms, vblank, period, vblank));
    // The small signed discrepancy in observed AMD callback timestamps is
    // allowed, but a future timestamp greater than one millisecond is not.
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank - 164_000, vblank, period, vblank - 164_000));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank - 2 * ms, vblank, period, vblank - 2 * ms));
}

test "do not schedule before a recent measured movement or after idle" {
    const now = 200 * ms;
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 99 * ms));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now - 16 * ms, 16 * ms, now));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 1 * ms, now));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 51 * ms, now));
}
