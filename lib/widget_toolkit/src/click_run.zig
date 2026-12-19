//! Count consecutive pointer presses for single, double and triple clicks.
//! The host supplies timestamps, thresholds and the field lifetime.
const std = @import("std");

/// One instance per active field; reset on lifecycle, edits and drag.
pub const ClickRun = struct {
    last: ?Press = null,
    const Press = struct { time: i64, x: f64, y: f64, count: u8 };

    pub fn reset(self: *ClickRun) void {
        self.last = null;
    }

    /// Call during an armed drag, not on ordinary button release.
    /// Once the pointer leaves the press slop, the next click starts fresh.
    pub fn dragMotion(self: *ClickRun, x: f64, y: f64, slop: f64) bool {
        const last = self.last orelse return false;
        if (@abs(x - last.x) <= slop and @abs(y - last.y) <= slop) return false;
        self.reset();
        return true;
    }

    pub fn press(self: *ClickRun, now: i64, x: f64, y: f64, shift: bool, max_ms: i64, slop: f64) u8 {
        if (shift) {
            self.reset();
            return 1;
        }
        var count: u8 = 1;
        if (self.last) |last| {
            if (now >= last.time and now -| last.time <= max_ms and
                @abs(x - last.x) <= slop and @abs(y - last.y) <= slop)
                count = last.count % 3 + 1;
        }
        self.last = .{ .time = now, .x = x, .y = y, .count = count };
        return count;
    }
};

test "each press measures from its immediate predecessor" {
    var run: ClickRun = .{};
    try std.testing.expectEqual(@as(u8, 1), run.press(10, 0, 0, false, 75, 1.5));
    try std.testing.expectEqual(@as(u8, 2), run.press(85, 1.5, -1.5, false, 75, 1.5));
    try std.testing.expectEqual(@as(u8, 3), run.press(160, 3, -3, false, 75, 1.5));
    try std.testing.expectEqual(@as(u8, 1), run.press(160, 3, -3, false, 75, 1.5));
}

test "shift and a drag beyond either axis discard the previous press" {
    var run: ClickRun = .{};
    _ = run.press(1, 0, 0, false, 50, 2);
    try std.testing.expectEqual(@as(u8, 1), run.press(2, 0, 0, true, 50, 2));
    try std.testing.expect(!run.dragMotion(3, 3, 2));
    try std.testing.expectEqual(@as(u8, 1), run.press(3, 0, 0, false, 50, 2));
    try std.testing.expect(!run.dragMotion(-2, 2, 2));
    try std.testing.expect(run.dragMotion(0, -2.01, 2));
    try std.testing.expectEqual(@as(u8, 1), run.press(4, 0, 0, false, 50, 2));
}
