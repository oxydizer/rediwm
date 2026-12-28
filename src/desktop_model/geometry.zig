//! Logical geometry, independent of Wayland, wlroots and native scene ABI.
//! Rectangles are half-open. Empty means a non-positive extent. Integer
//! endpoints use i64 so even untrusted i32 positions/lengths cannot overflow.
//! Transforms outside the representable i32 origin return error.Overflow.
const std = @import("std");

pub const Transform = enum { normal, rotate_90, rotate_180, rotate_270, flipped, flipped_90, flipped_180, flipped_270 };

/// The four physical sides, not a protocol mask or ABI.
pub const Edges = struct {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,

    pub fn isNone(self: Edges) bool {
        return !self.top and !self.bottom and !self.left and !self.right;
    }

    pub fn cursorName(self: Edges) [*:0]const u8 {
        if (self.top and self.left) return "nw-resize";
        if (self.top and self.right) return "ne-resize";
        if (self.bottom and self.left) return "sw-resize";
        if (self.bottom and self.right) return "se-resize";
        if (self.top) return "n-resize";
        if (self.bottom) return "s-resize";
        if (self.left) return "w-resize";
        if (self.right) return "e-resize";
        return "default";
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn empty(self: Rect) bool {
        return self.width <= 0 or self.height <= 0;
    }
    pub fn right(self: Rect) i64 {
        return @as(i64, self.x) + self.width;
    }
    pub fn bottom(self: Rect) i64 {
        return @as(i64, self.y) + self.height;
    }
    pub fn containsPoint(self: Rect, x: f64, y: f64) bool {
        return !self.empty() and x >= @as(f64, @floatFromInt(self.x)) and
            y >= @as(f64, @floatFromInt(self.y)) and
            x < @as(f64, @floatFromInt(self.right())) and y < @as(f64, @floatFromInt(self.bottom()));
    }
    pub fn containsRect(self: Rect, other: Rect) bool {
        return !self.empty() and !other.empty() and other.x >= self.x and
            other.y >= self.y and other.right() <= self.right() and other.bottom() <= self.bottom();
    }
    pub fn intersection(self: Rect, other: Rect) ?Rect {
        if (self.empty() or other.empty()) return null;
        const x = @max(self.x, other.x);
        const y = @max(self.y, other.y);
        const w = @min(self.right(), other.right()) - x;
        const h = @min(self.bottom(), other.bottom()) - y;
        if (w <= 0 or h <= 0) return null;
        // An intersection is never larger than either original extent.
        return .{ .x = x, .y = y, .width = @intCast(w), .height = @intCast(h) };
    }
    pub fn equal(self: Rect, other: Rect) bool {
        if (self.empty() or other.empty()) return self.empty() and other.empty();
        return std.meta.eql(self, other);
    }
    /// Match the half-open cursor boundary: the closest point is at least
    /// one Wayland fixed-point unit inside the right/bottom edge.
    pub fn closestPoint(self: Rect, x: f64, y: f64) ?struct { x: f64, y: f64 } {
        if (self.empty()) return null;
        const left: f64 = @floatFromInt(self.x);
        const top: f64 = @floatFromInt(self.y);
        const max_x = @as(f64, @floatFromInt(self.right())) - 1.0 / 256.0;
        const max_y = @as(f64, @floatFromInt(self.bottom())) - 1.0 / 256.0;
        return .{
            .x = if (x < left) left else if (x > max_x) max_x else x,
            .y = if (y < top) top else if (y > max_y) max_y else y,
        };
    }
    pub fn transformed(self: Rect, t: Transform, width: i32, height: i32) error{Overflow}!Rect {
        const box = transformedFields(i64, self.x, self.y, self.width, self.height, t, width, height);
        return .{
            .x = std.math.cast(i32, box.x) orelse return error.Overflow,
            .y = std.math.cast(i32, box.y) orelse return error.Overflow,
            .width = @intCast(box.width),
            .height = @intCast(box.height),
        };
    }
};

pub const FRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    pub fn empty(self: FRect) bool {
        return self.width <= 0 or self.height <= 0;
    }
    pub fn equal(self: FRect, other: FRect) bool {
        if (self.empty() or other.empty()) return self.empty() and other.empty();
        return self.x == other.x and self.y == other.y and self.width == other.width and self.height == other.height;
    }
    pub fn transformed(self: FRect, t: Transform, width: f64, height: f64) FRect {
        const box = transformedFields(f64, self.x, self.y, self.width, self.height, t, width, height);
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }
};

fn transformedFields(comptime T: type, x: T, y: T, w: T, h: T, t: Transform, width: T, height: T) struct { x: T, y: T, width: T, height: T } {
    return switch (t) {
        .normal => .{ .x = x, .y = y, .width = w, .height = h },
        .rotate_90 => .{ .x = height - y - h, .y = x, .width = h, .height = w },
        .rotate_180 => .{ .x = width - x - w, .y = height - y - h, .width = w, .height = h },
        .rotate_270 => .{ .x = y, .y = width - x - w, .width = h, .height = w },
        .flipped => .{ .x = width - x - w, .y = y, .width = w, .height = h },
        .flipped_90 => .{ .x = y, .y = x, .width = h, .height = w },
        .flipped_180 => .{ .x = x, .y = height - y - h, .width = w, .height = h },
        .flipped_270 => .{ .x = height - y - h, .y = width - x - w, .width = h, .height = w },
    };
}

test "half-open integer rectangles, empty equality and safe wide endpoints" {
    const a: Rect = .{ .x = -20, .y = -10, .width = 30, .height = 15 };
    const b: Rect = .{ .x = 5, .y = -20, .width = 20, .height = 20 };
    try std.testing.expect(a.containsPoint(-20, -10));
    try std.testing.expect(a.containsPoint(9.9, 4.9));
    try std.testing.expect(!a.containsPoint(10, 0));
    try std.testing.expect(!a.containsPoint(0, 5));
    try std.testing.expectEqual(Rect{ .x = 5, .y = -10, .width = 5, .height = 10 }, a.intersection(b).?);
    try std.testing.expect(!a.containsRect(b));
    try std.testing.expect(a.containsRect(a));
    const empty: Rect = .{ .x = 1, .y = -1, .width = -1, .height = 9 };
    try std.testing.expect(empty.equal(.{ .x = 0, .y = 0, .width = 0, .height = 0 }));
    try std.testing.expect(!a.containsRect(empty) and a.intersection(empty) == null and empty.closestPoint(0, 0) == null);
    const nearest = a.closestPoint(10, 5).?;
    try std.testing.expectEqual(10.0 - 1.0 / 256.0, nearest.x);
    try std.testing.expect(a.containsPoint(nearest.x, nearest.y));
    const wide: Rect = .{ .x = std.math.maxInt(i32), .y = std.math.minInt(i32), .width = 10, .height = 1 };
    try std.testing.expect(wide.containsPoint(@as(f64, @floatFromInt(std.math.maxInt(i32))) + 9.5, @floatFromInt(wide.y)));
    try std.testing.expectEqual(wide, wide.intersection(wide).?);
    try std.testing.expectError(error.Overflow, wide.transformed(.rotate_90, 0, 10));
}

test "eight transforms preserve orientation and fractions" {
    const a: Rect = .{ .x = -3, .y = 5, .width = 7, .height = 9 };
    const f: FRect = .{ .x = -3.25, .y = 5.5, .width = 7.75, .height = 9.25 };
    try std.testing.expectEqual(Rect{ .x = 6, .y = -3, .width = 9, .height = 7 }, try a.transformed(.rotate_90, 100, 20));
    try std.testing.expectEqual(a, try (try a.transformed(.rotate_90, 100, 20)).transformed(.rotate_270, 20, 100));
    try std.testing.expectEqual(f, f.transformed(.flipped_90, 100, 20).transformed(.flipped_90, 20, 100));
}
