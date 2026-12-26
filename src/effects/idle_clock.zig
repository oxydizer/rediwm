//! The clock the decorative loops run on: the light around a surface's rim
//! and around the focused field, and drifting smoke. It keeps time while the
//! user interacts, slows to a stop once input has been quiet for a while, and
//! goes on from the same reading at the next input, so nothing jumps and an
//! idle surface needs no frames.
const std = @import("std");

const IdleClock = @This();

/// Full speed for this long after the last input, then easing to a stop.
pub const hold_ms: i64 = 10000;
pub const settle_ms: i64 = 500;

/// The reading at `input_ms`.
base_ms: i64 = 0,
/// The last input; null before the first, when the clock stands still.
input_ms: ?i64 = null,

/// The clock's reading. It never runs backward or faster than real time.
pub fn read(self: IdleClock, now_ms: i64) i64 {
    const age = std.math.clamp(now_ms - (self.input_ms orelse return self.base_ms), 0, hold_ms + settle_ms);
    if (age <= hold_ms) return self.base_ms + age;
    // The speed falls evenly from 1 to 0 across `settle_ms`.
    const slowing = age - hold_ms;
    return self.base_ms + hold_ms + slowing - @divFloor(slowing * slowing, 2 * settle_ms);
}

/// Whether the clock stands still until the next input.
pub fn stopped(self: IdleClock, now_ms: i64) bool {
    return now_ms - (self.input_ms orelse return true) >= hold_ms + settle_ms;
}

pub fn noteInput(self: *IdleClock, now_ms: i64) void {
    self.base_ms = self.read(now_ms);
    self.input_ms = now_ms;
}

test "the clock keeps time after input, eases to a stop and holds its reading" {
    const expectEqual = std.testing.expectEqual;
    var clock: IdleClock = .{};
    try std.testing.expect(clock.stopped(5000));
    try expectEqual(@as(i64, 0), clock.read(5000));

    clock.noteInput(5000);
    try expectEqual(@as(i64, hold_ms), clock.read(5000 + hold_ms));
    var previous = clock.read(5000);
    var now: i64 = 5000;
    while (now <= 5000 + hold_ms + settle_ms + 100) : (now += 1) {
        const reading = clock.read(now);
        try std.testing.expect(reading >= previous and reading - previous <= 1);
        previous = reading;
    }
    const end = 5000 + hold_ms + settle_ms;
    try std.testing.expect(!clock.stopped(end - 1) and clock.stopped(end));
    try expectEqual(clock.read(end), clock.read(end + 60_000));
}

test "input resumes the clock from where it stopped, at full speed" {
    var clock: IdleClock = .{};
    clock.noteInput(0);
    const held = clock.read(60_000);
    clock.noteInput(60_000);
    try std.testing.expect(!clock.stopped(60_000));
    try std.testing.expectEqual(held, clock.read(60_000));
    try std.testing.expectEqual(held + 32, clock.read(60_032));
    // Input while it slows down is not a jump either.
    const slowing = 60_000 + hold_ms + @divExact(settle_ms, 2);
    const reading = clock.read(slowing);
    clock.noteInput(slowing);
    try std.testing.expectEqual(reading, clock.read(slowing));
    try std.testing.expectEqual(reading + 32, clock.read(slowing + 32));
}

/// Surface and focused-field dots hold their phase during a short fade-in.
/// Smoke retains the ordinary IdleClock behavior.
pub const RimTrace = struct {
    pub const rise_ms: i64 = 180;
    pub const pulse_ms: i64 = 120;
    pub const peak: f32 = 1.35;

    pub const Sample = struct {
        reading_ms: i64,
        strength: f32,
    };

    base_ms: i64 = 0,
    input_ms: ?i64 = null,
    rise_start_ms: i64 = 0,
    rise_from: f32 = 0,

    fn ease(elapsed: i64, duration: i64) f32 {
        const t = @as(f32, @floatFromInt(std.math.clamp(elapsed, 0, duration))) / @as(f32, @floatFromInt(duration));
        return t * t * (3 - 2 * t);
    }

    pub fn sample(self: RimTrace, now_ms: i64) Sample {
        const input = self.input_ms orelse return .{ .reading_ms = self.base_ms, .strength = 0 };
        const age = std.math.clamp(now_ms - input, 0, hold_ms + settle_ms);
        const settling = @max(0, age - hold_ms);
        // Hold the saved phase throughout the fade-in. When settling, ease
        // the speed to zero exactly as the original decorative clock did.
        const run_start = @max(input, self.rise_start_ms + rise_ms);
        const running = @max(0, @min(now_ms, input + hold_ms) - run_start);
        const reading = self.base_ms + running + settling - @divFloor(settling * settling, 2 * settle_ms);
        const strength = if (now_ms < self.rise_start_ms + rise_ms)
            std.math.lerp(self.rise_from, 1, ease(now_ms - self.rise_start_ms, rise_ms))
        else if (age <= hold_ms)
            @as(f32, 1)
        else if (settling <= pulse_ms)
            std.math.lerp(@as(f32, 1), peak, ease(settling, pulse_ms))
        else
            std.math.lerp(peak, 0, ease(settling - pulse_ms, settle_ms - pulse_ms));
        return .{ .reading_ms = reading, .strength = strength };
    }

    /// Includes the first, still-transparent sample of a new rise.
    pub fn active(self: RimTrace, now_ms: i64) bool {
        const input = self.input_ms orelse return false;
        return now_ms - input < hold_ms + settle_ms;
    }

    pub fn noteInput(self: *RimTrace, now_ms: i64) void {
        const before = self.sample(now_ms);
        // An input during fade-out returns smoothly from the current
        // brightness and phase. Repeated movement never restarts fade-in.
        if (self.input_ms == null or now_ms - self.input_ms.? > hold_ms) {
            self.rise_start_ms = now_ms;
            self.rise_from = before.strength;
        }
        self.base_ms = before.reading_ms;
        self.input_ms = now_ms;
    }
};

test "rim dot pulses then vanishes and reappears at the saved phase" {
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    var rim: RimTrace = .{};
    try equal(@as(f32, 0), rim.sample(0).strength);
    try expect(!rim.active(0));
    rim.noteInput(1000);
    try expect(rim.active(1000));
    try equal(@as(i64, 0), rim.sample(1000 + RimTrace.rise_ms).reading_ms);
    try equal(@as(f32, 1), rim.sample(1000 + RimTrace.rise_ms).strength);
    const hold = 1000 + hold_ms;
    try equal(@as(f32, 1), rim.sample(hold).strength);
    try equal(RimTrace.peak, rim.sample(hold + RimTrace.pulse_ms).strength);
    try expect(rim.sample(hold + settle_ms - 1).strength > 0);
    try expect(rim.active(hold + settle_ms - 1));
    try expect(!rim.active(hold + settle_ms));
    const hidden = rim.sample(hold + settle_ms);
    try equal(@as(f32, 0), hidden.strength);
    try equal(hidden, rim.sample(hold + 60000));
    const resumed = hold + 60000;
    rim.noteInput(resumed);
    try expect(rim.active(resumed));
    try equal(hidden, rim.sample(resumed));
    const halfway = rim.sample(resumed + @divExact(RimTrace.rise_ms, 2));
    try expect(halfway.strength > 0 and halfway.strength < 1);
    try equal(hidden.reading_ms, halfway.reading_ms);
    rim.noteInput(resumed + @divExact(RimTrace.rise_ms, 2));
    try equal(halfway, rim.sample(resumed + @divExact(RimTrace.rise_ms, 2)));
    try equal(hidden.reading_ms, rim.sample(resumed + RimTrace.rise_ms).reading_ms);
    try equal(@as(f32, 1), rim.sample(resumed + RimTrace.rise_ms).strength);
    try equal(hidden.reading_ms + 32, rim.sample(resumed + RimTrace.rise_ms + 32).reading_ms);
}

test "rim dot reverses a partial fade without a phase or brightness jump" {
    var rim: RimTrace = .{};
    rim.noteInput(0);
    const reversal = hold_ms + 300;
    const before = rim.sample(reversal);
    rim.noteInput(reversal);
    try std.testing.expectEqual(before, rim.sample(reversal));
    const later = rim.sample(reversal + RimTrace.rise_ms);
    try std.testing.expectEqual(before.reading_ms, later.reading_ms);
    try std.testing.expectEqual(@as(f32, 1), later.strength);
    try std.testing.expectEqual(later.reading_ms + 16, rim.sample(reversal + RimTrace.rise_ms + 16).reading_ms);
}
