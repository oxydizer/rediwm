//! Map a fractional menu row to the highlight drawn between two row boxes.
//! The host supplies the animated position and the current row layout.
const std = @import("std");

/// The two rows a fractional position sits between, and how far toward the next.
pub const Ends = struct { index: usize = 0, next: usize = 0, fraction: f32 = 0 };

pub fn ends(count: usize, pos: f32) Ends {
    if (count == 0) return .{};
    const last: f32 = @floatFromInt(count - 1);
    const clamped = std.math.clamp(pos, 0, last);
    const index: usize = @intFromFloat(@floor(clamped));
    return .{
        .index = index,
        .next = @min(index + 1, count - 1),
        .fraction = clamped - @as(f32, @floatFromInt(index)),
    };
}

/// Keep the full precision of the menu painter's logical coordinates.
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    pub fn contains(rect: Rect, x: f64, y: f64) bool {
        return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
    }
};

/// A fill sitting `fraction` of the way from `low` to `high`.
pub fn glideBox(low: Rect, high: Rect, fraction: f32) Rect {
    const t: f64 = fraction;
    return .{
        .x = low.x + (high.x - low.x) * t,
        .y = low.y + (high.y - low.y) * t,
        .w = low.w + (high.w - low.w) * t,
        .h = low.h + (high.h - low.h) * t,
    };
}

test "empty and single-row menus have no second endpoint" {
    try std.testing.expectEqual(Ends{}, ends(0, 2.5));
    try std.testing.expectEqual(Ends{}, ends(1, 0.75));
}

test "highlight stops at the first and last rows" {
    try std.testing.expectEqual(Ends{ .next = 1 }, ends(4, -0.25));
    try std.testing.expectEqual(Ends{ .index = 3, .next = 3 }, ends(4, 3.25));
}

test "highlight follows unequal rows across a separator at a fractional position" {
    const span = ends(4, 1.25);
    try std.testing.expectEqual(Ends{ .index = 1, .next = 2, .fraction = 0.25 }, span);
    const low: Rect = .{ .x = 6, .y = 38, .w = 204, .h = 32 };
    const high: Rect = .{ .x = 8, .y = 77, .w = 200, .h = 30 };
    const box = glideBox(low, high, span.fraction);
    try std.testing.expectEqual(Rect{ .x = 6.5, .y = 47.75, .w = 203, .h = 31.5 }, box);
    try std.testing.expect(box.contains(box.x, box.y));
    try std.testing.expect(!box.contains(box.x + box.w, box.y));
    try std.testing.expect(!box.contains(box.x, box.y + box.h));
}
