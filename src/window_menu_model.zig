//! Logical window-menu placement and rows shared by Classic and Clint.
const std = @import("std");

pub const padding = 6;
pub const row_height = 32;
pub const separator = 7;
pub const natural_width = 216;
pub const Action = enum(u32) { maximize = 1, restore, minimize, close, exit_fullscreen };

pub fn height(count: usize) i32 {
    if (count == 0) return 0;
    const n: i32 = @intCast(count);
    return 2 * padding + row_height * n + separator * (n - 1);
}

// The same position as Classic's app-icon menu: below, then above, then
// clamp to the live logical work area. Its caller has already sized the menu.
pub fn place(comptime Box: type, bounds: Box, anchor: Box, width: i32, h: i32) Box {
    var y = anchor.y + anchor.height + 4;
    if (y + h > bounds.y + bounds.height) y = anchor.y - h - 4;
    return .{
        .x = std.math.clamp(anchor.x, bounds.x, @max(bounds.x, bounds.x + bounds.width - width)),
        .y = std.math.clamp(y, bounds.y, @max(bounds.y, bounds.y + bounds.height - h)),
        .width = width,
        .height = h,
    };
}

pub fn row(comptime Box: type, width: i32, index: usize) Box {
    return .{
        .x = padding,
        .y = padding + @as(i32, @intCast(index)) * (row_height + separator),
        .width = @max(0, width - 2 * padding),
        .height = row_height,
    };
}

pub fn contains(box: anytype, x: f64, y: f64) bool {
    const bx: f64 = @floatFromInt(box.x);
    const by: f64 = @floatFromInt(box.y);
    return x >= bx and y >= by and x < bx + @as(f64, @floatFromInt(box.width)) and y < by + @as(f64, @floatFromInt(box.height));
}

pub fn hit(comptime Box: type, box: Box, count: usize, x: f64, y: f64) ?usize {
    if (!contains(box, x, y)) return null;
    const lx = x - @as(f64, @floatFromInt(box.x));
    const ly = y - @as(f64, @floatFromInt(box.y));
    for (0..count) |index| if (contains(row(Box, box.width, index), lx, ly)) return index;
    return null;
}

test "window menu clamps below and above logical anchors and excludes separators" {
    const Box = struct { x: i32 = 0, y: i32 = 0, width: i32, height: i32 };
    const bounds: Box = .{ .x = -800, .y = 30, .width = 800, .height = 550 };
    const a = place(Box, bounds, .{ .x = -10, .y = 560, .width = 1, .height = 1 }, natural_width, height(3));
    try std.testing.expectEqual(Box{ .x = -216, .y = 434, .width = 216, .height = 122 }, a);
    try std.testing.expectEqual(@as(?usize, 0), hit(Box, a, 3, -209.9, 440.1));
    try std.testing.expectEqual(@as(?usize, null), hit(Box, a, 3, -209.9, 472.1));
    try std.testing.expectEqual(@as(?usize, 2), hit(Box, a, 3, -209.9, 520));
    const b = place(Box, bounds, .{ .x = -850, .y = 30, .width = 1, .height = 1 }, natural_width, height(1));
    try std.testing.expectEqual(Box{ .x = -800, .y = 35, .width = 216, .height = 44 }, b);
}
