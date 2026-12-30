//! Bounded asynchronous fixture pointer drag. Coordinates are preflighted
//! before pressing; each later step uses the real seat button lease.
const std = @import("std");
const geometry = @import("motion_geometry.zig");

pub const moves: u8 = 10;
pub const release: u8 = moves + 1;
pub const interval_ms: i32 = 8;
pub const Plan = struct {
    start: geometry.Point,
    end: geometry.Point,
    button: u32,
    epoch: u64,
    layout: u64,

    pub fn point(self: Plan, step: u8) geometry.Point {
        std.debug.assert(step <= moves);
        const fraction = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(moves));
        return .{
            .x = self.start.x + (self.end.x - self.start.x) * fraction,
            .y = self.start.y + (self.end.y - self.start.y) * fraction,
        };
    }
};

test "fixture drag has exact endpoints and ten fractional layout moves" {
    const t = std.testing;
    const plan: Plan = .{ .start = .{ .x = -799, .y = 2 }, .end = .{ .x = -773, .y = 15 }, .button = 0x110, .epoch = 1, .layout = 2 };
    try t.expectEqual(plan.start, plan.point(0));
    try t.expectApproxEqAbs(@as(f64, -796.4), plan.point(1).x, 0.00001);
    try t.expectApproxEqAbs(@as(f64, 3.3), plan.point(1).y, 0.00001);
    try t.expectEqual(plan.end, plan.point(moves));
}
