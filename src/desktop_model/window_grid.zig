//! The window grid's cells: where the grid opens, which cell the pointer,
//! a flick, a key or an arrow picks, and what the second page's cells do.
//! Hosts own the input, the window, the commands and drawing.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

/// Around the cells, between them, and above them for the title.
pub const padding = 8;
pub const gap = 4;
pub const header = 26;

/// The second page's commands.
pub const Action = enum { always_on_top, fullscreen, close, workspace_prev, workspace_next, float_toggle, always_float_app, undo };

/// `Slot` names the nine segments of the host's control band.
pub fn Grid(comptime Slot: type) type {
    return struct {
        /// Cells in drawing order. Labels follow the physical numeric keypad.
        pub const slots = [9]Slot{ .top_left, .top, .top_right, .left, .center, .right, .bottom_left, .bottom, .bottom_right };
        pub const digits = "789456123";

        /// An open grid, in layout coordinates, with cells `cell` wide.
        pub const Frame = struct {
            box: Rect,
            cell: i32,

            /// A grid with its center cell at (`x`, `y`), or as near as
            /// `usable` allows.
            pub fn at(x: f64, y: f64, cell: i32, usable: Rect) Frame {
                const width = 3 * cell + 2 * gap + 2 * padding;
                const height = header + width;
                const left: i32 = @as(i32, @intFromFloat(@round(x))) - toCenter(cell);
                const top: i32 = @as(i32, @intFromFloat(@round(y))) - header - toCenter(cell);
                return .{ .cell = cell, .box = .{
                    .x = std.math.clamp(left, usable.x, @max(usable.x, usable.x + usable.width - width)),
                    .y = std.math.clamp(top, usable.y, @max(usable.y, usable.y + usable.height - height)),
                    .width = width,
                    .height = height,
                } };
            }

            /// Whether (x, y) is in the center cell, where a flick starts. A
            /// grid moved to fit the screen does not open under the pointer.
            pub fn inCenter(frame: Frame, x: f64, y: f64) bool {
                const half: f64 = @floatFromInt(@divTrunc(frame.cell, 2));
                const from = frame.offset(x, y);
                return @abs(from[0]) <= half and @abs(from[1]) <= half;
            }

            /// The cell at (x, y); null in the gaps and outside.
            pub fn slotAt(frame: Frame, x: f64, y: f64) ?Slot {
                const from = frame.offset(x, y);
                return cellAt(from[0], from[1], @floatFromInt(frame.cell), gap);
            }

            /// The cell a pointer moving from (from_x, from_y) to (x, y)
            /// leaves the grid through; null while it is inside.
            pub fn leavesBy(frame: Frame, from_x: f64, from_y: f64, x: f64, y: f64) ?Slot {
                const start = frame.offset(from_x, from_y);
                const end = frame.offset(x, y);
                return exitSlot(start[0], start[1], end[0], end[1], @floatFromInt(frame.cell), gap);
            }

            /// (x, y) from the center cell's middle.
            fn offset(frame: Frame, x: f64, y: f64) [2]f64 {
                return .{ x - @as(f64, @floatFromInt(frame.box.x + toCenter(frame.cell))), y - @as(f64, @floatFromInt(frame.box.y + header + toCenter(frame.cell))) };
            }

            fn toCenter(cell: i32) i32 {
                return padding + cell + gap + @divTrunc(cell, 2);
            }
        };

        pub fn actionAt(slot: Slot) ?Action {
            return switch (slot) {
                .top_left => .always_on_top,
                .top => .fullscreen,
                .top_right => .close,
                .left => .workspace_prev,
                .right => .workspace_next,
                .bottom_left => .float_toggle,
                .bottom => .always_float_app,
                .bottom_right => .undo,
                .center => null,
            };
        }

        /// The cell at offset (`dx`, `dy`) from the center cell's middle, with cells
        /// `cell` wide and `spacing` apart; null in the gaps and outside.
        pub fn cellAt(dx: f64, dy: f64, cell: f64, spacing: f64) ?Slot {
            const pitch = cell + spacing;
            const half = cell / 2;
            const column = std.math.round(dx / pitch);
            const row = std.math.round(dy / pitch);
            if (@abs(column) > 1 or @abs(row) > 1) return null;
            if (@abs(dx - column * pitch) > half or @abs(dy - row * pitch) > half) return null;
            const index: usize = @intFromFloat((row + 1) * 3 + (column + 1));
            return slots[index];
        }

        /// The cell a pointer moving from offset (`from_dx`, `from_dy`) to (`dx`,
        /// `dy`) leaves the grid through: where its path crosses the outer edge of
        /// the cells (`cell` wide, `spacing` apart, offsets from the center cell's
        /// middle). The margin beyond counts as outside, so a grid pushed against a
        /// screen edge can still be left there. Null while the pointer is inside.
        pub fn exitSlot(from_dx: f64, from_dy: f64, dx: f64, dy: f64, cell: f64, spacing: f64) ?Slot {
            const edge = cell * 1.5 + spacing;
            if (@max(@abs(dx), @abs(dy)) <= edge) return null;
            var x = dx;
            var y = dy;
            if (@max(@abs(from_dx), @abs(from_dy)) <= edge) {
                // The first point of the move on the edge.
                var t: f64 = 1;
                if (@abs(dx) > edge) t = @min(t, (std.math.copysign(edge, dx) - from_dx) / (dx - from_dx));
                if (@abs(dy) > edge) t = @min(t, (std.math.copysign(edge, dy) - from_dy) / (dy - from_dy));
                x = from_dx + (dx - from_dx) * t;
                y = from_dy + (dy - from_dy) * t;
            }
            // Halfway across each gap divides the columns and rows.
            const split = (cell + spacing) / 2;
            const column: usize = if (x < -split) 0 else if (x > split) 2 else 1;
            const row: usize = if (y < -split) 0 else if (y > split) 2 else 1;
            if (column == 1 and row == 1) return null;
            return slots[row * 3 + column];
        }

        /// Main-row digits and the keypad follow the same labels (7 is top left).
        /// The keypad works with or without Num Lock.
        pub fn slotForKey(sym: u32) ?Slot {
            if (sym >= '1' and sym <= '9') return slots[std.mem.indexOfScalar(u8, digits, @intCast(sym)).?];
            const keypad = [_]struct { syms: [2]u32, slot: Slot }{
                .{ .syms = .{ 0xffb7, 0xff95 }, .slot = .top_left },
                .{ .syms = .{ 0xffb8, 0xff97 }, .slot = .top },
                .{ .syms = .{ 0xffb9, 0xff9a }, .slot = .top_right },
                .{ .syms = .{ 0xffb4, 0xff96 }, .slot = .left },
                .{ .syms = .{ 0xffb5, 0xff9d }, .slot = .center },
                .{ .syms = .{ 0xffb6, 0xff98 }, .slot = .right },
                .{ .syms = .{ 0xffb1, 0xff9c }, .slot = .bottom_left },
                .{ .syms = .{ 0xffb2, 0xff99 }, .slot = .bottom },
                .{ .syms = .{ 0xffb3, 0xff9b }, .slot = .bottom_right },
            };
            for (keypad) |entry| if (entry.syms[0] == sym or entry.syms[1] == sym) return entry.slot;
            return null;
        }

        /// The cell an arrow key moves the highlight to, stopping at the edges.
        pub fn step(from: Slot, sym: u32) Slot {
            const index = std.mem.indexOfScalar(Slot, &slots, from).?;
            var column = index % 3;
            var row = index / 3;
            switch (sym) {
                0xff51 => column -|= 1,
                0xff53 => column = @min(2, column + 1),
                0xff52 => row -|= 1,
                0xff54 => row = @min(2, row + 1),
                else => {},
            }
            return slots[row * 3 + column];
        }
    };
}

/// The nearest numbered workspace that exists before or after the one holding
/// slot `own`, without wrapping. `slots` have an `exists`; the first `count`
/// are workspaces 1 to `count`, and slot `count + n` is a zone of workspace n.
pub fn neighborWorkspace(slots: anytype, count: u8, own: u8, forward: bool) ?u8 {
    if (own == 0) return null;
    const current: usize = (own - 1) % count;
    for (1..count) |distance| {
        const index = if (forward) current + distance else current -% distance;
        if (index >= count) return null;
        if (slots[index].exists) return @intCast(index + 1);
    }
    return null;
}

const TestSlot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };
const test_grid = Grid(TestSlot);

test "window grid cells, gaps and outside" {
    try std.testing.expectEqual(@as(?TestSlot, .center), test_grid.cellAt(0, 0, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .right), test_grid.cellAt(68, 0, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .top_left), test_grid.cellAt(-68, -68, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .bottom), test_grid.cellAt(10, 90, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, null), test_grid.cellAt(34, 0, 64, 4)); // the gap
    try std.testing.expectEqual(@as(?TestSlot, null), test_grid.cellAt(200, 0, 64, 4));
}

test "window grid flicks run the cell they leave through" {
    // Cells 64 wide, 4 apart: the outer edge is 100 from the middle.
    try std.testing.expectEqual(@as(?TestSlot, null), test_grid.exitSlot(0, 0, 90, -90, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .right), test_grid.exitSlot(0, 0, 120, 10, 64, 4));
    // A diagonal stroke that grazed the top cell leaves through the corner.
    try std.testing.expectEqual(@as(?TestSlot, .top_right), test_grid.exitSlot(30, -90, 70, -110, 64, 4));
    // A fast flick straight from the center: where its path crosses the edge.
    try std.testing.expectEqual(@as(?TestSlot, .right), test_grid.exitSlot(0, 0, 300, -90, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .top_right), test_grid.exitSlot(0, 0, 300, -200, 64, 4));
    try std.testing.expectEqual(@as(?TestSlot, .bottom_left), test_grid.exitSlot(-20, 20, -400, 380, 64, 4));
    // Back over the top cell's own stretch of edge.
    try std.testing.expectEqual(@as(?TestSlot, .top), test_grid.exitSlot(10, -80, 12, -104, 64, 4));
}

test "window grid keys: digits by label, keypad by position" {
    for (test_grid.digits, test_grid.slots) |digit, slot| {
        try std.testing.expectEqual(@as(?TestSlot, slot), test_grid.slotForKey(digit));
        try std.testing.expectEqual(@as(?TestSlot, slot), test_grid.slotForKey(@as(u32, 0xffb0) + (digit - '0')));
    }
    try std.testing.expectEqual(@as(?TestSlot, .bottom_left), test_grid.slotForKey('1'));
    try std.testing.expectEqual(@as(?TestSlot, .top_right), test_grid.slotForKey('9'));
    try std.testing.expectEqual(@as(?TestSlot, .top_left), test_grid.slotForKey(0xffb7)); // KP_7
    try std.testing.expectEqual(@as(?TestSlot, .bottom_left), test_grid.slotForKey(0xff9c)); // KP_End
    try std.testing.expectEqual(@as(?TestSlot, null), test_grid.slotForKey('0'));
    try std.testing.expectEqual(TestSlot.top, test_grid.step(.center, 0xff52));
    try std.testing.expectEqual(TestSlot.top_left, test_grid.step(.top_left, 0xff51));
}

test "a grid opens with its center under the pointer, or as near as the screen allows" {
    const usable: Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    const open = test_grid.Frame.at(500, 400, 64, usable);
    try std.testing.expect(open.inCenter(500, 400) and open.slotAt(500, 400) == .center);
    try std.testing.expectEqual(@as(?TestSlot, .right), open.leavesBy(500, 400, 700, 400));
    const corner = test_grid.Frame.at(5, 5, 64, usable);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 216, .height = 242 }, corner.box);
    try std.testing.expect(!corner.inCenter(5, 5));
}

test "workspace steps skip missing ones and stop at the ends" {
    const slots = [_]struct { exists: bool }{ .{ .exists = true }, .{ .exists = false }, .{ .exists = true } };
    try std.testing.expectEqual(@as(?u8, 3), neighborWorkspace(&slots, 3, 1, true));
    try std.testing.expectEqual(@as(?u8, 1), neighborWorkspace(&slots, 3, 3, false));
    try std.testing.expectEqual(@as(?u8, null), neighborWorkspace(&slots, 3, 3, true));
    try std.testing.expectEqual(@as(?u8, null), neighborWorkspace(&slots, 3, 1, false));
}

test "workspace steps pass over zones and start from a zone's own workspace" {
    // Workspaces 1 and 2 of three, both split: slots 4 and 5 are their zones.
    const slots = [_]struct { exists: bool }{ .{ .exists = true }, .{ .exists = true }, .{ .exists = false }, .{ .exists = true }, .{ .exists = true }, .{ .exists = false } };
    try std.testing.expectEqual(@as(?u8, null), neighborWorkspace(&slots, 3, 2, true));
    try std.testing.expectEqual(@as(?u8, 2), neighborWorkspace(&slots, 3, 4, true));
    try std.testing.expectEqual(@as(?u8, null), neighborWorkspace(&slots, 3, 4, false));
    try std.testing.expectEqual(@as(?u8, 1), neighborWorkspace(&slots, 3, 5, false));
}
