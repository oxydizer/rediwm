//! Clock text geometry in logical pixels, shared by sizing and painting.
const std = @import("std");

const beside_gap: i32 = 8;
const time_height: i32 = 20;
const date_height: i32 = 16;
const stacked_gap: i32 = 1;

pub fn contentWidth(time_width: i32, date_width: i32, beside: bool) i32 {
    if (beside and date_width > 0) return time_width + 1 + beside_gap + date_width + 1;
    return @max(time_width, date_width) + 1;
}

const Run = struct { x: i32, y: i32, h: i32 };
pub const Layout = struct { time: Run, date: Run };

pub fn place(width: i32, height: i32, time_width: i32, date_width: i32, beside: bool) Layout {
    if (beside and date_width > 0) {
        const x = @divTrunc(width - contentWidth(time_width, date_width, true), 2);
        return .{
            .time = .{ .x = x, .y = @divTrunc(height - time_height, 2), .h = time_height },
            .date = .{ .x = x + time_width + 1 + beside_gap, .y = @divTrunc(height - date_height, 2), .h = date_height },
        };
    }
    const stack_height = time_height + if (date_width > 0) date_height + stacked_gap else 0;
    const y = @divTrunc(height - stack_height, 2);
    return .{
        .time = .{ .x = @divTrunc(width - time_width - 1, 2), .y = y, .h = time_height },
        .date = .{ .x = @divTrunc(width - date_width - 1, 2), .y = y + time_height + stacked_gap, .h = date_height },
    };
}

test "stacked preserves centered rows and hiding the date centers just time" {
    const stacked = place(61, 43, 50, 55, false);
    try std.testing.expectEqual(Run{ .x = 5, .y = 3, .h = 20 }, stacked.time);
    try std.testing.expectEqual(Run{ .x = 2, .y = 24, .h = 16 }, stacked.date);
    try std.testing.expectEqual(@as(i32, 56), contentWidth(50, 55, false));
    try std.testing.expectEqual(@as(i32, 51), contentWidth(50, 0, true));
    try std.testing.expectEqual(place(51, 44, 50, 0, false), place(51, 44, 50, 0, true));
}

test "beside fits both runs and centers each vertically without an overlap" {
    const width = contentWidth(50, 55, true);
    const side = place(width + 6, 44, 50, 55, true);
    try std.testing.expectEqual(@as(i32, 3), side.time.x);
    try std.testing.expectEqual(@as(i32, 8), side.date.x - side.time.x - 51);
    try std.testing.expectEqual(width + 3, side.date.x + 56);
    try std.testing.expectEqual(@as(i32, 22), side.time.y + @divTrunc(side.time.h, 2));
    try std.testing.expectEqual(@as(i32, 22), side.date.y + @divTrunc(side.date.h, 2));
}
