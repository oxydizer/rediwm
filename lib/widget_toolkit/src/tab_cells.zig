//! Equal-sized tabs within an already fitted strip. Indices start at the
//! first visible tab, regardless of which page the host is displaying.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const TabCells = struct {
    first: Rect,
    vertical: bool,
    gap: f32,
    close_button: ?struct { max_size: f32, padding_y: f32, inset_right: f32 },

    pub fn pitch(self: TabCells) f32 {
        return (if (self.vertical) self.first.h else self.first.w) + self.gap;
    }

    pub fn tab(self: TabCells, index: usize) Rect {
        var box = self.first;
        const offset = @as(f32, @floatFromInt(index)) * self.pitch();
        if (self.vertical) box.y += offset else box.x += offset;
        return box;
    }

    pub fn close(self: TabCells, index: usize) Rect {
        const button = self.close_button orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const box = self.tab(index);
        const size = @max(0, @min(button.max_size, box.h - 2 * button.padding_y));
        return .{ .x = box.x + box.w - size - button.inset_right, .y = box.y + (box.h - size) / 2, .w = size, .h = size };
    }

    pub const Hit = union(enum) { tab: usize, close: usize };

    /// Test each close button before its tab. On very narrow tabs a close
    /// button can extend into the gap, so preserve the order of the cells.
    pub fn hit(self: TabCells, count: usize, x: f64, y: f64) ?Hit {
        for (0..count) |i| {
            if (contains(self.close(i), x, y)) return .{ .close = i };
            if (contains(self.tab(i), x, y)) return .{ .tab = i };
        }
        return null;
    }

    fn contains(box: Rect, x: f64, y: f64) bool {
        return x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h;
    }
};

test "fractional tab edges exclude gaps and close wins within its cell" {
    const cells = TabCells{
        .first = .{ .x = 0.5, .y = 1, .w = 50.25, .h = 20 },
        .vertical = false,
        .gap = 4,
        .close_button = .{ .max_size = 22, .padding_y = 2, .inset_right = 3 },
    };
    try std.testing.expect(cells.hit(0, 1, 2) == null);
    try std.testing.expect(cells.hit(2, 50.75, 3) == null);
    try std.testing.expectEqual(TabCells.Hit{ .tab = 1 }, cells.hit(2, 54.75, 1).?);
    try std.testing.expectEqual(Rect{ .x = 86, .y = 3, .w = 16, .h = 16 }, cells.close(1));
    try std.testing.expectEqual(TabCells.Hit{ .close = 1 }, cells.hit(2, 86, 3).?);
    try std.testing.expectEqual(TabCells.Hit{ .tab = 1 }, cells.hit(2, 102, 3).?);
}

test "vertical compact cells hide close and narrow tabs keep hit order" {
    var cells = TabCells{
        .first = .{ .x = 10, .y = 0, .w = 8, .h = 30 },
        .vertical = true,
        .gap = 4,
        .close_button = null,
    };
    try std.testing.expectEqual(TabCells.Hit{ .tab = 1 }, cells.hit(2, 11, 34).?);
    try std.testing.expect(cells.hit(2, 11, 30) == null);
    cells.close_button = .{ .max_size = 22, .padding_y = 2, .inset_right = 3 };
    try std.testing.expectEqual(TabCells.Hit{ .close = 1 }, cells.hit(2, 9, 38).?);
    cells.vertical = false;
    try std.testing.expectEqual(TabCells.Hit{ .tab = 0 }, cells.hit(2, 16, 5).?);
    try std.testing.expectEqual(TabCells.Hit{ .close = 1 }, cells.hit(2, 19, 5).?);
}
