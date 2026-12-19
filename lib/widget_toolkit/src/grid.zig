//! Logical-pixel grids for uniform controls and variable-height cards.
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

/// One column below the breakpoint, two at or above it. A spanning child clears
/// both columns, and the next card always starts at the earliest free top.
pub const CardGrid = struct {
    width: f32,
    gap: f32,
    columns: usize,
    next_y: [2]f32 = .{ 0, 0 },

    pub fn init(width: f32, gap: f32, breakpoint: f32) CardGrid {
        return .{ .width = width, .gap = gap, .columns = if (width >= breakpoint) 2 else 1 };
    }

    pub const Slot = struct { col: usize, x: f32, y: f32, width: f32, spans: bool };

    pub fn slot(grid: CardGrid, span: bool) Slot {
        if (span or grid.columns == 1)
            return .{ .col = 0, .x = 0, .y = @max(grid.next_y[0], grid.next_y[1]), .width = grid.width, .spans = true };
        const column_width = (grid.width - grid.gap) / 2;
        const col: usize = if (grid.next_y[0] <= grid.next_y[1]) 0 else 1;
        return .{ .col = col, .x = if (col == 0) 0 else column_width + grid.gap, .y = grid.next_y[col], .width = column_width, .spans = false };
    }

    pub fn advance(grid: *CardGrid, placed: Slot, child_height: f32) void {
        const next = placed.y + child_height + grid.gap;
        grid.next_y[placed.col] = next;
        if (placed.spans) grid.next_y[1] = next;
    }

    pub fn height(grid: CardGrid) f32 {
        return @max(0, @max(grid.next_y[0], grid.next_y[1]) - grid.gap);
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

test "cards fill the shorter column and resume on the left after a span" {
    var grid = CardGrid.init(100.5, 4.5, 100.5);
    try std.testing.expectEqual(@as(f32, 0), grid.height());
    const left = grid.slot(false);
    try std.testing.expectEqual(@as(f32, 48), left.width);
    grid.advance(left, 30);
    const right = grid.slot(false);
    try std.testing.expectEqual(@as(f32, 52.5), right.x);
    grid.advance(right, 10);
    const below = grid.slot(false);
    try std.testing.expectEqual(right.col, below.col);
    try std.testing.expectEqual(@as(f32, 14.5), below.y);
    grid.advance(below, 8);
    const wide = grid.slot(true);
    try std.testing.expectEqual(@as(f32, 34.5), wide.y);
    try std.testing.expectEqual(grid.width, wide.width);
    grid.advance(wide, 12);
    const last = grid.slot(false);
    try std.testing.expectEqual(left.col, last.col);
    try std.testing.expectEqual(@as(f32, 51), last.y);
    grid.advance(last, 6);
    try std.testing.expectEqual(@as(f32, 57), grid.height());
}
