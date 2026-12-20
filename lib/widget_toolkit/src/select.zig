//! Dropdown placement and option rows in logical pixels.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const SelectRows = struct {
    bounds: Rect,
    padding: f32,
    row_height: f32,

    pub const Metrics = struct { padding: f32, row_height: f32, gap: f32 };

    /// Prefer below when the options fit or both sides have equal space.
    /// Keep the padding even when there is no room for a complete row.
    pub fn place(root: Rect, field: Rect, option_count: usize, metrics: Metrics) SelectRows {
        const below = @max(0, root.y + root.h - (field.y + field.h) - metrics.gap);
        const above = @max(0, field.y - root.y - metrics.gap);
        const desired = @as(f32, @floatFromInt(option_count)) * metrics.row_height + metrics.padding * 2;
        const up = below < desired and above > below;
        const available = if (up) above else below;
        const rows = @max(0, @floor((available - metrics.padding * 2) / metrics.row_height));
        const height = @min(desired, rows * metrics.row_height + metrics.padding * 2);
        const width = @min(field.w, root.w);
        return .{
            .bounds = .{
                .x = std.math.clamp(field.x, root.x, root.x + root.w - width),
                .y = if (up) field.y - metrics.gap - height else field.y + field.h + metrics.gap,
                .w = width,
                .h = height,
            },
            .padding = metrics.padding,
            .row_height = metrics.row_height,
        };
    }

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

test "popup prefers an exact fit below, then flips and clips to whole rows" {
    const metrics: SelectRows.Metrics = .{ .padding = 5, .row_height = 32.5, .gap = 6 };
    const root: Rect = .{ .x = 10, .y = 0, .w = 100, .h = 201 };
    const field: Rect = .{ .x = 60.5, .y = 100, .w = 75, .h = 20 };
    const below = SelectRows.place(root, field, 2, metrics);
    try std.testing.expectEqual(Rect{ .x = 35, .y = 126, .w = 75, .h = 75 }, below.bounds);
    const above = SelectRows.place(root, field, 3, metrics);
    try std.testing.expectEqual(Rect{ .x = 35, .y = 19, .w = 75, .h = 75 }, above.bounds);
    try std.testing.expectEqual(2, above.visibleCount());
    try std.testing.expectEqual(@as(?usize, 2), above.optionAt(1, 3, 40, 56.5));
}

test "equal cramped sides keep a padding-only popup below within the root width" {
    const rows = SelectRows.place(.{ .x = -2, .y = 0, .w = 80, .h = 40 }, .{ .x = -10, .y = 10, .w = 100, .h = 20 }, 2, .{ .gap = 6, .padding = 5, .row_height = 32 });
    try std.testing.expectEqual(Rect{ .x = -2, .y = 36, .w = 80, .h = 10 }, rows.bounds);
    try std.testing.expectEqual(0, rows.visibleCount());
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
