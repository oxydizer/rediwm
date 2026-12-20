//! Geometry of the option rows inside a host-positioned dropdown.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const SelectRows = struct {
    bounds: Rect,
    padding: f32,
    row_height: f32,

    /// Capacity in whole rows, independent of the number of options.
    pub fn visibleCount(self: SelectRows) usize {
        std.debug.assert(self.row_height > 0);
        return @intFromFloat(@max(0, @floor((self.bounds.h - self.padding * 2) / self.row_height)));
    }

    /// Coordinates share the bounds' origin. Disabled rows still have a hit.
    pub fn optionAt(self: SelectRows, first_visible: usize, option_count: usize, x: f32, y: f32) ?usize {
        const bounds = self.bounds;
        if (x < bounds.x + self.padding or x >= bounds.x + bounds.w - self.padding) return null;
        const top = bounds.y + self.padding;
        if (y < top or y >= bounds.y + bounds.h - self.padding) return null;
        // Subtract the same rounded edge that accepted the hit.
        const row: usize = @intFromFloat(@floor((y - top) / self.row_height));
        if (row >= self.visibleCount() or row >= option_count -| first_visible) return null;
        return first_visible + row;
    }
};

test "scrolled select hits only complete rows within the padded bounds" {
    const rows: SelectRows = .{
        .bounds = .{ .x = 10, .y = 20, .w = 100, .h = 76 },
        .padding = 5,
        .row_height = 32.5,
    };
    try std.testing.expectEqual(2, rows.visibleCount());
    try std.testing.expectEqual(@as(?usize, 3), rows.optionAt(3, 5, 15, 25));
    try std.testing.expectEqual(@as(?usize, 4), rows.optionAt(3, 5, 104, 57.5));
    try std.testing.expectEqual(null, rows.optionAt(3, 5, 14, 25));
    try std.testing.expectEqual(null, rows.optionAt(3, 5, 105, 25));
    try std.testing.expectEqual(null, rows.optionAt(3, 5, 15, 24));
    try std.testing.expectEqual(null, rows.optionAt(3, 6, 15, 90));
    try std.testing.expectEqual(null, rows.optionAt(3, 4, 15, 58));
    try std.testing.expectEqual(null, rows.optionAt(0, 0, 15, 25));
}

test "a fractional popup accepts the exact top edge of its first visible row" {
    const rows: SelectRows = .{
        .bounds = .{ .x = 10, .y = 27.002, .w = 100, .h = 75 },
        .padding = 5,
        .row_height = 32.5,
    };
    const top = rows.bounds.y + rows.padding;
    try std.testing.expectEqual(null, rows.optionAt(3, 5, 20, top - 0.001));
    try std.testing.expectEqual(@as(?usize, 3), rows.optionAt(3, 5, 20, top));
    try std.testing.expectEqual(@as(?usize, 4), rows.optionAt(3, 5, 20, top + rows.row_height * 1.5));
}
