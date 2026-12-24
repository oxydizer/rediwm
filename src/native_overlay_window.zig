//! Conservative per-grab eligibility model. A real compositor can abandon a
//! promoted scene instantly; never replace a partially covered window with
//! an unconditional topmost overlay.
const std = @import("std");
pub const Box = struct { x: i32, y: i32, width: i32, height: i32 };

pub fn contains(output: Box, window: Box) bool {
    if (output.width <= 0 or output.height <= 0 or window.width <= 0 or window.height <= 0) return false;
    return window.x >= output.x and window.y >= output.y and
        @as(i64, window.x) + window.width <= @as(i64, output.x) + output.width and
        @as(i64, window.y) + window.height <= @as(i64, output.y) + output.height;
}

pub const Gate = struct {
    map_id: u64 = 0,

    pub fn observe(self: *Gate, id: u64) bool {
        if (id == 0) {
            self.map_id = 0;
            return false;
        }
        if (self.map_id == id) return false;
        self.map_id = id;
        return true;
    }
};

test "one expensive preflight per observed grab" {
    var gate: Gate = .{};
    try std.testing.expect(!gate.observe(0));
    try std.testing.expect(gate.observe(1));
    try std.testing.expect(!gate.observe(1));
    try std.testing.expect(!gate.observe(0));
    try std.testing.expect(gate.observe(1));
    try std.testing.expect(gate.observe(2));
}

test "reject clipping and integer overflow" {
    const screen: Box = .{ .x = 0, .y = 0, .width = 1920, .height = 1200 };
    try std.testing.expect(contains(screen, .{ .x = 10, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = -1, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = 1800, .y = 10, .width = 320, .height = 240 }));
    try std.testing.expect(!contains(screen, .{ .x = std.math.maxInt(i32), .y = 10, .width = 320, .height = 240 }));
}
