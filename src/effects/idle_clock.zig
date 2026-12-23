//! The clock the decorative loops run on: the light around a surface's rim
//! and around the focused field, and drifting smoke. It keeps time while the
//! user interacts, slows to a stop once input has been quiet for a while, and
//! goes on from the same reading at the next input, so nothing jumps and an
//! idle surface needs no frames.
const std = @import("std");

const IdleClock = @This();

/// Full speed for this long after the last input, then easing to a stop.
pub const hold_ms: i64 = 2000;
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
