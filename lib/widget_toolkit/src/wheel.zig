const std = @import("std");

/// The rate estimate is a leaky integral of notches with this time constant.
/// Each notch reads it *before* adding itself, so the first of a run is 1x
/// and isolated clicks never accelerate.
const rate_tau_ms: f32 = 100;
/// Notches/s below which there is no acceleration: deliberate clicking,
/// including a whole detent's burst of high-resolution partial notches.
const rate_floor: f32 = 8;
/// Notches/s above the floor that add 1x at gain 1.
const rate_span: f32 = 6;
/// High-resolution wheels split a detent into fragments this close together;
/// they share the detent's multiplier instead of counting each other.
const burst_gap_ms: i64 = 20;

/// One wheel run's speed. Keep one per thing being scrolled, per axis.
pub const WheelRate = struct {
    /// Notches/s, decayed to `ms`.
    rate: f32 = 0,
    ms: i64 = 0,
    dir: f32 = 0,
    /// The multiplier the current detent was given, and how much of that
    /// detent (in notches) has arrived as high-resolution fragments.
    boost: f32 = 1,
    burst: f32 = 0,

    /// Per-notch distance multiplier for `notches` (signed, fractional for
    /// high-resolution wheels) arriving at `now_ms`. Measures notches over
    /// time, not events: a detent split into four quarters is one notch.
    pub fn multiplier(self: *WheelRate, notches: f32, now_ms: i64, gain: f32, cap: f32) f32 {
        const dir: f32 = if (notches < 0) -1 else 1;
        const elapsed = @max(0, now_ms - self.ms);
        const same_detent = dir == self.dir and elapsed < burst_gap_ms and self.burst < 1;
        var rate = self.rate * @exp(-@as(f32, @floatFromInt(elapsed)) / rate_tau_ms);
        // Turning around starts a new run.
        if (dir != self.dir) rate = 0;
        self.rate = rate + @abs(notches) * 1000 / rate_tau_ms;
        self.ms = now_ms;
        self.dir = dir;
        if (same_detent) {
            self.burst += @abs(notches);
            return self.boost;
        }
        self.burst = @abs(notches);
        const extra = gain * @max(0, rate - rate_floor) / rate_span;
        self.boost = std.math.clamp(1 + extra, 1, @max(1, cap));
        return self.boost;
    }
};

test "fragments share a boost until a full detent or a 20 ms gap" {
    var run: WheelRate = .{};
    try std.testing.expectEqual(1, run.multiplier(2, 100, 1, 5));
    const boost = run.multiplier(0.5, 110, 1, 5);
    try std.testing.expect(boost > 1);
    var paused = run;
    try std.testing.expectEqual(boost, run.multiplier(0.5, 129, 0, 1));
    try std.testing.expectEqual(1, run.multiplier(0.5, 130, 0, 5));
    try std.testing.expectEqual(1, paused.multiplier(0.5, 130, 1, 1));
}

test "reversing mid-detent starts a new run with only the incoming fraction" {
    var run: WheelRate = .{};
    _ = run.multiplier(-4, 100, 1, 5);
    try std.testing.expectEqual(3, run.multiplier(-0.25, 101, 1, 3));
    try std.testing.expectEqual(1, run.multiplier(0.25, 102, 1, 3));
    try std.testing.expectEqual(2.5, run.rate);
    try std.testing.expectEqual(0.25, run.burst);
}
