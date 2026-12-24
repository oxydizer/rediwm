//! Opt-in fixed-refresh scheduling experiment with bounded safety margin.
//! The timer never extends an existing deadline and is armed only for dirty
//! work. Integer millisecond rounding is deliberately toward an earlier wake.
const std = @import("std");
const ms = std.time.ns_per_ms;

pub fn delayMs(now: u64, last_vblank: u64, period: u64, last_move: u64, margin_ns: u64) u32 {
    if (now == 0 or last_vblank == 0 or last_move == 0 or last_move > now or
        now - last_move > 100 * ms or period < 2 * ms or period > 50 * ms or
        last_vblank > now +| ms) return 0;
    // Do not extrapolate after idle or a missed flip. Render immediately when
    // the deadline has already passed. Zero selects the qualified half-
    // refresh margin. A fixed margin larger than the period means no hold.
    const reserve = if (margin_ns == 0) period / 2 else margin_ns;
    if (reserve >= period) return 0;
    const deadline = last_vblank +| (period - reserve);
    if (deadline <= now) return 0;
    return @intCast((deadline - now) / ms);
}

// On the first new risky observation during the fixed-margin experiment,
// return to half-refresh for the rest of the session. Do not quietly recover
// a smaller margin or mask the regression in qualification.
pub const Budget = struct {
    requested_ms: u32 = 0,
    baseline: ?u64 = null,
    backed_off: bool = false,

    pub fn observe(self: *Budget, risks: u64) bool {
        if (self.requested_ms == 0 or self.backed_off) return false;
        if (self.baseline) |before| {
            if (before != risks) {
                self.backed_off = true;
                return true;
            }
        } else self.baseline = risks;
        return false;
    }

    pub fn marginNs(self: *const Budget) u64 {
        return if (self.backed_off) 0 else @as(u64, self.requested_ms) * ms;
    }
};

test "hold at most half a refresh, rounding toward an earlier wake" {
    const period = 16_666_667;
    const vblank = 100 * ms;
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank, vblank, period, vblank, 0));
    try std.testing.expectEqual(@as(u32, 4), delayMs(vblank + 4 * ms, vblank, period, vblank, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank + 8 * ms, vblank, period, vblank, 0));
    // The small signed discrepancy in observed AMD callback timestamps is
    // allowed, but a future timestamp greater than one millisecond is not.
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank - 164_000, vblank, period, vblank - 164_000, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank - 2 * ms, vblank, period, vblank - 2 * ms, 0));
}

test "do not schedule before a recent measured movement or after idle" {
    const now = 200 * ms;
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 99 * ms, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now - 16 * ms, 16 * ms, now, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 1 * ms, now, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 51 * ms, now, 0));
}


test "five millisecond reserve never extends past the safe wake" {
    const at = 100 * ms;
    try std.testing.expectEqual(@as(u32, 11), delayMs(at, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 7), delayMs(at + 4 * ms, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 0), delayMs(at + 11 * ms, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 0), delayMs(at, at, 4 * ms, at, 5 * ms));
}

test "a new risk reverts the budget for the rest of the experiment" {
    var budget: Budget = .{ .requested_ms = 5 };
    try std.testing.expect(!budget.observe(3)); // ignore startup history
    try std.testing.expectEqual(@as(u64, 5 * ms), budget.marginNs());
    try std.testing.expect(!budget.observe(3));
    try std.testing.expect(budget.observe(4));
    try std.testing.expectEqual(@as(u64, 0), budget.marginNs());
    try std.testing.expect(!budget.observe(4));
    try std.testing.expectEqual(@as(u64, 0), budget.marginNs());
}
