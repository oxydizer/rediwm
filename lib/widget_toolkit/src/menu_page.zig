//! Layout and hit testing for one page of a menu in local coordinates.
const std = @import("std");
const Rect = @import("menu_highlight.zig").Rect;

pub const Metrics = struct {
    capacity: usize,
    padding: i32,
    row_height: i32,
    separator_space: i32,
};

/// The host chooses the first item and offers rows until add returns false.
/// Read the saved slots for both drawing and hit testing.
pub fn MenuPage(comptime metrics: Metrics) type {
    const padding = metrics.padding;
    const row_height = metrics.row_height;
    const separator_space = metrics.separator_space;
    return struct {
        const Page = @This();
        pub const capacity = metrics.capacity;
        pub const Slot = struct {
            top: i32,
            /// A separator line is drawn above this row.
            separator: bool,
        };

        /// The menu's index of the page's first row.
        first: usize = 0,
        len: usize = 0,
        slots: [capacity]Slot = undefined,
        bottom: i32 = padding,

        /// Places the next row, unless the menu would then be taller than
        /// `max_height`; the first row always goes on. A separator at the top of a
        /// page would divide nothing, so the first row never has one.
        pub fn add(page: *Page, separator: bool, max_height: i32) bool {
            const divided = separator and page.len > 0;
            const top = page.bottom + @as(i32, if (divided) separator_space else 0);
            if (page.len == capacity or (page.len > 0 and top + row_height + padding > max_height)) return false;
            page.slots[page.len] = .{ .top = top, .separator = divided };
            page.len += 1;
            page.bottom = top + row_height;
            return true;
        }

        /// The menu's height with these rows.
        pub fn height(page: *const Page) i32 {
            return page.bottom + padding;
        }

        /// The menu's index one past the page's last row.
        pub fn end(page: *const Page) usize {
            return page.first + page.len;
        }

        /// The box of the page's `i`th row in a menu `menu_width` wide.
        pub fn rowBox(page: *const Page, i: usize, menu_width: i32) Rect {
            return .{ .x = @floatFromInt(padding), .y = @floatFromInt(page.slots[i].top), .w = @floatFromInt(menu_width - 2 * padding), .h = @floatFromInt(row_height) };
        }

        /// The menu's index of the row under a point.
        pub fn rowAt(page: *const Page, x: f64, y: f64, menu_width: i32) ?usize {
            for (0..page.len) |i| if (page.rowBox(i, menu_width).contains(x, y)) return page.first + i;
            return null;
        }
    };
}

test "separators fit exactly, rejected rows leave the page unchanged" {
    const Page = MenuPage(.{ .capacity = 2, .padding = 2, .row_height = 10, .separator_space = 3 });
    var page: Page = .{ .first = 7 };
    try std.testing.expectEqual(4, page.height());
    try std.testing.expectEqual(null, page.rowAt(2, 2, 40));
    try std.testing.expect(page.add(true, 0));
    try std.testing.expect(!page.slots[0].separator);
    try std.testing.expect(!page.add(true, 26));
    try std.testing.expectEqual(14, page.height());
    try std.testing.expect(page.add(true, 27));
    try std.testing.expect(!page.add(false, 100));
    try std.testing.expectEqual(9, page.end());
    try std.testing.expectEqual(27, page.height());
    try std.testing.expectEqual(null, page.rowAt(2, 14.75, 40));
    try std.testing.expectEqual(@as(?usize, 8), page.rowAt(37.75, 15, 40));
    try std.testing.expectEqual(null, page.rowAt(38, 15, 40));
    try std.testing.expectEqual(null, page.rowAt(2, 25, 40));
}
