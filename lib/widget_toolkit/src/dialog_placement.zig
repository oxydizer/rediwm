//! Pointer placement for a dialog embedded in its host's content.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

/// The host supplies the edge margin and decides which presses start a drag.
/// canGrab receives the dialog width and pointer coordinates local to the dialog.
pub fn DialogPlacement(comptime margin: f32, comptime canGrab: fn (f32, f64, f64) bool) type {
    return struct {
        const Self = @This();

        dx: f32 = 0,
        dy: f32 = 0,
        grab: ?struct { x: f64, y: f64 } = null,

        pub fn box(self: Self, centered: Rect, w: i32, h: i32) Rect {
            var result = centered;
            result.x = std.math.clamp(centered.x + self.dx, margin, @max(margin, @as(f32, @floatFromInt(w)) - centered.w - margin));
            result.y = std.math.clamp(centered.y + self.dy, margin, @max(margin, @as(f32, @floatFromInt(h)) - centered.h - margin));
            return result;
        }

        pub fn button(self: *Self, centered: Rect, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
            if (!pressed) {
                const grabbed = self.grab != null;
                self.grab = null;
                return grabbed;
            }
            const placed = self.box(centered, w, h);
            const px = x - placed.x;
            const py = y - placed.y;
            if (!canGrab(placed.w, px, py)) return false;
            self.grab = .{ .x = px, .y = py };
            return true;
        }

        pub fn motion(self: *Self, centered: Rect, w: i32, h: i32, x: f64, y: f64) bool {
            const grab = self.grab orelse return false;
            const old = self.box(centered, w, h);
            self.dx = @as(f32, @floatCast(x - grab.x)) - centered.x;
            self.dy = @as(f32, @floatCast(y - grab.y)) - centered.y;
            const placed = self.box(centered, w, h);
            self.dx = placed.x - centered.x;
            self.dy = placed.y - centered.y;
            return placed.x != old.x or placed.y != old.y;
        }
    };
}

fn titleHit(width: f32, x: f64, y: f64) bool {
    return x >= 0 and x < width - 20 and y >= 0 and y < 20;
}

test "a grab preserves fractional offsets and releases outside the host" {
    const centered: Rect = .{ .x = 50, .y = 30, .w = 100, .h = 40 };
    var placement: DialogPlacement(5, titleHit) = .{};
    try std.testing.expect(!placement.button(centered, 200, 100, 130, 35, true));
    try std.testing.expect(!placement.motion(centered, 200, 100, 80, 40));
    try std.testing.expect(placement.button(centered, 200, 100, 62.75, 34.5, true));
    try std.testing.expect(placement.motion(centered, 200, 100, 72, 41));
    try std.testing.expectEqual(Rect{ .x = 59.25, .y = 36.5, .w = 100, .h = 40 }, placement.box(centered, 200, 100));
    try std.testing.expect(placement.button(centered, 200, 100, -1, -1, false));
    try std.testing.expect(!placement.button(centered, 200, 100, -1, -1, false));
    try std.testing.expect(!placement.motion(centered, 200, 100, 50, 30));
}

test "movement clamps at both margins and reports only visible changes" {
    const centered: Rect = .{ .x = 50, .y = 30, .w = 100, .h = 40 };
    var placement: DialogPlacement(8, titleHit) = .{};
    try std.testing.expect(placement.button(centered, 200, 100, 60, 35, true));
    try std.testing.expect(placement.motion(centered, 200, 100, 300, 200));
    try std.testing.expectEqual(Rect{ .x = 92, .y = 52, .w = 100, .h = 40 }, placement.box(centered, 200, 100));
    try std.testing.expect(!placement.motion(centered, 200, 100, 301, 201));
    try std.testing.expectEqual(Rect{ .x = 8, .y = 8, .w = 100, .h = 40 }, placement.box(centered, 90, 35));
    try std.testing.expect(placement.motion(centered, 200, 100, -50, -50));
    try std.testing.expectEqual(@as(f32, -42), placement.dx);
    try std.testing.expectEqual(@as(f32, -22), placement.dy);
}
