/// Column cursors shared by both layout passes. A spanning child clears
/// both columns, and the next card always starts at the earliest free top.
pub const Grid = struct {
    width: f32,
    gap: f32,
    columns: usize,
    next_y: [2]f32 = .{ 0, 0 },

    pub fn init(width: f32, gap: f32, breakpoint: f32) Grid {
        return .{ .width = width, .gap = gap, .columns = if (width >= breakpoint) 2 else 1 };
    }

    pub const Slot = struct { col: usize, x: f32, y: f32, width: f32, spans: bool };

    pub fn slot(grid: Grid, span: bool) Slot {
        if (span or grid.columns == 1)
            return .{ .col = 0, .x = 0, .y = @max(grid.next_y[0], grid.next_y[1]), .width = grid.width, .spans = true };
        const column_width = (grid.width - grid.gap) / 2;
        const col: usize = if (grid.next_y[0] <= grid.next_y[1]) 0 else 1;
        return .{ .col = col, .x = if (col == 0) 0 else column_width + grid.gap, .y = grid.next_y[col], .width = column_width, .spans = false };
    }

    pub fn advance(grid: *Grid, placed: Slot, child_height: f32) void {
        const next = placed.y + child_height + grid.gap;
        grid.next_y[placed.col] = next;
        if (placed.spans) grid.next_y[1] = next;
    }

    pub fn height(grid: Grid) f32 {
        return @max(0, @max(grid.next_y[0], grid.next_y[1]) - grid.gap);
    }
};
