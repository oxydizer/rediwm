//! Shared frame-sampled motion for expandable drawers. Input only sets its target;
//! painting and hit testing both use the last sampled fraction.
const std = @import("std");
const anim = @import("anim.zig");

const slide_ms = 200;

pub const Motion = struct {
    sampled: ?f32 = null,
    curve: anim.Anim = .{},

    pub fn fraction(self: Motion, open: bool) f32 {
        return self.sampled orelse target(open);
    }

    pub fn step(self: *Motion, now: i64, open: bool) bool {
        const goal = target(open);
        const previous = self.sampled orelse {
            self.curve.cancel(goal);
            self.sampled = goal;
            return false;
        };
        if (self.curve.to != goal) self.curve = anim.Anim.initDuration(previous, goal, now, slide_ms, .out_cubic);
        const next = std.math.clamp(self.curve.value(now), 0, 1);
        if (self.curve.settled(now) and self.curve.active()) self.curve.cancel(goal);
        self.sampled = next;
        return previous != next;
    }

    pub fn snap(self: *Motion, open: bool) void {
        const goal = target(open);
        self.sampled = goal;
        self.curve.cancel(goal);
    }

    fn target(open: bool) f32 {
        return if (open) 1 else 0;
    }
};

test "Shared drawer reverses from the displayed fraction and settles" {
    var motion: Motion = .{};
    try std.testing.expect(!motion.step(0, false));
    _ = motion.step(10, true);
    try std.testing.expect(motion.step(70, true));
    const opened = motion.fraction(true);
    try std.testing.expect(opened > 0 and opened < 1);
    _ = motion.step(70, false);
    try std.testing.expectEqual(opened, motion.fraction(false));
    try std.testing.expect(motion.step(120, false));
    try std.testing.expect(motion.fraction(false) < opened);
    try std.testing.expect(motion.step(400, false));
    try std.testing.expectEqual(@as(f32, 0), motion.fraction(false));
    try std.testing.expect(!motion.step(420, false));
}

test "Shared drawer skips motion when reduced motion is enabled" {
    const previous = anim.reducedMotion();
    defer anim.setReducedMotion(previous);
    anim.setReducedMotion(true);
    var motion: Motion = .{};
    _ = motion.step(0, false);
    try std.testing.expect(motion.step(10, true));
    try std.testing.expectEqual(@as(f32, 1), motion.fraction(true));
    try std.testing.expect(motion.step(11, false));
    try std.testing.expectEqual(@as(f32, 0), motion.fraction(false));
}
