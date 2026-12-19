//! Equal-width segments shared by painting and pointer selection.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const Layout = struct {
    bounds: Rect,
    count: usize,
    cell_width: f32,

    pub fn init(bounds: Rect, count: usize) Layout {
        return .{
            .bounds = bounds,
            .count = count,
            .cell_width = if (count == 0) 0 else bounds.w / @as(f32, @floatFromInt(count)),
        };
    }

    /// The full rectangle of a segment, before any paint-only insets.
    pub fn cell(self: Layout, index: usize) Rect {
        std.debug.assert(index < self.count);
        return .{
            .x = self.bounds.x + self.cell_width * @as(f32, @floatFromInt(index)),
            .y = self.bounds.y,
            .w = self.cell_width,
            .h = self.bounds.h,
        };
    }

    /// Pick a segment along the x axis. Clamp to the ends during a drag
    /// outside the control. The host decides which pointer events reach it.
    pub fn indexAt(self: Layout, x: f32) ?usize {
        if (self.count == 0 or self.cell_width <= 0 or !std.math.isFinite(x)) return null;
        const relative = x - self.bounds.x;
        const index = std.math.clamp(@divFloor(relative, self.cell_width), 0, @as(f32, @floatFromInt(self.count - 1)));
        return @intFromFloat(index);
    }
};

test "drawn cells have the same centers and boundaries as pointer selection" {
    const layout = Layout.init(.{ .x = 4.25, .y = 9, .w = 91.5, .h = 20 }, 3);
    try std.testing.expectEqual(Rect{ .x = 34.75, .y = 9, .w = 30.5, .h = 20 }, layout.cell(1));
    for (0..layout.count) |index| {
        const box = layout.cell(index);
        try std.testing.expectEqual(index, layout.indexAt(box.x + box.w / 2).?);
        try std.testing.expectEqual(index, layout.indexAt(box.x).?);
    }
}

test "pointer selection clamps to the first and last segment" {
    const layout = Layout.init(.{ .x = 4, .y = 0, .w = 90, .h = 20 }, 3);
    try std.testing.expectEqual(0, layout.indexAt(-100).?);
    try std.testing.expectEqual(0, layout.indexAt(33.99).?);
    try std.testing.expectEqual(1, layout.indexAt(34).?);
    try std.testing.expectEqual(2, layout.indexAt(94).?);
    try std.testing.expectEqual(2, layout.indexAt(100).?);
    try std.testing.expectEqual(null, layout.indexAt(std.math.nan(f32)));
}

test "empty or zero-width controls have no pointer selection" {
    try std.testing.expectEqual(null, Layout.init(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, 0).indexAt(0));
    try std.testing.expectEqual(null, Layout.init(.{ .x = 0, .y = 0, .w = 0, .h = 20 }, 2).indexAt(0));
}
