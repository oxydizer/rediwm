//! Logical-pixel tracks for uniformly sized controls with optional spans.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const Grid = struct {
    x: f32,
    y: f32,
    cell_width: f32,
    cell_height: f32,
    gap: f32,

    /// Rows and columns are zero-based. Spans must be at least one.
    pub fn cell(self: Grid, column: usize, row: usize, columns: usize, rows: usize) Rect {
        std.debug.assert(columns > 0 and rows > 0);
        return .{
            .x = self.x + @as(f32, @floatFromInt(column)) * (self.cell_width + self.gap),
            .y = self.y + @as(f32, @floatFromInt(row)) * (self.cell_height + self.gap),
            .w = self.cell_width * @as(f32, @floatFromInt(columns)) + self.gap * @as(f32, @floatFromInt(columns - 1)),
            .h = self.cell_height * @as(f32, @floatFromInt(rows)) + self.gap * @as(f32, @floatFromInt(rows - 1)),
        };
    }
};

test "Calculator-style grid preserves both spans and their adjacent gaps" {
    const grid: Grid = .{ .x = 16, .y = 112, .cell_width = 76, .cell_height = 46, .gap = 8 };
    const zero = grid.cell(0, 5, 2, 1);
    const decimal = grid.cell(2, 5, 1, 1);
    const equals = grid.cell(3, 4, 1, 2);
    try std.testing.expectEqual(Rect{ .x = 16, .y = 382, .w = 160, .h = 46 }, zero);
    try std.testing.expectEqual(zero.x + zero.w + 8, decimal.x);
    try std.testing.expectEqual(decimal.x + decimal.w + 8, equals.x);
    try std.testing.expectEqual(decimal.y + decimal.h, equals.y + equals.h);
}
