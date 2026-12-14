//! A down-scroll run may restore a window, but never minimize it in the
//! same run. Mouse wheels have no axis-stop event: rearm after an idle gap.
const std = @import("std");

const TitlebarWheel = @This();
const rearm_ms: u32 = 250;

restore_run_ms: ?u32 = null,

pub const Action = enum { none, maximize, restore, minimize };

pub fn action(self: *TitlebarWheel, time_ms: u32, direction: f64, maximized: bool) Action {
    if (direction < 0) return if (maximized) .none else .maximize;
    if (!(direction > 0)) return .none;
    if (maximized) {
        self.restore_run_ms = time_ms;
        return .restore;
    }
    if (self.restore_run_ms) |last_ms| {
        if (time_ms -% last_ms < rearm_ms) {
            self.restore_run_ms = time_ms;
            return .none;
        }
        self.restore_run_ms = null;
    }
    return .minimize;
}

test "wheel actions keep a normal-size stop after restoring" {
    var wheel: TitlebarWheel = .{};
    try std.testing.expectEqual(.none, wheel.action(0, 0, false));
    try std.testing.expectEqual(.maximize, wheel.action(10, -1, false));
    try std.testing.expectEqual(.none, wheel.action(20, -1, true));
    try std.testing.expectEqual(.restore, wheel.action(30, 4, true));
    try std.testing.expectEqual(.none, wheel.action(40, 1, false));
    try std.testing.expectEqual(.none, wheel.action(200, 1, false));
    try std.testing.expectEqual(.none, wheel.action(380, 1, false));
    try std.testing.expectEqual(.minimize, wheel.action(630, 1, false));
}

test "a normal window minimizes without a prior restore, and time can wrap" {
    var wheel: TitlebarWheel = .{};
    try std.testing.expectEqual(.minimize, wheel.action(0, 1, false));
    try std.testing.expectEqual(.restore, wheel.action(std.math.maxInt(u32) - 10, 1, true));
    try std.testing.expectEqual(.none, wheel.action(2, 1, false));
    try std.testing.expectEqual(.minimize, wheel.action(252, 1, false));
}
