const testing = @import("std").testing;
const radio = @import("radio_list.zig");
const Rect = @import("geometry.zig").Rect;

test "tab stop prefers enabled selection and skips disabled selection" {
    var options = [_]radio.Option{ .{ .enabled = false }, .{}, .{ .selected = true } };
    try testing.expectEqual(@as(?usize, 2), radio.tabStop(&options));
    options[2].enabled = false;
    try testing.expectEqual(@as(?usize, 1), radio.tabStop(&options));
    options[2].selected = false;
    try testing.expectEqual(@as(?usize, 1), radio.tabStop(&options));
}

test "arrows skip disabled rows and wrap from both endpoints" {
    const disabled: radio.Option = .{ .enabled = false };
    const options = [_]radio.Option{ disabled, .{}, disabled, .{ .selected = true }, .{}, disabled };
    try testing.expectEqual(@as(?usize, 3), radio.adjacent(&options, 1, true));
    try testing.expectEqual(@as(?usize, 1), radio.adjacent(&options, 3, false));
    try testing.expectEqual(@as(?usize, 4), radio.adjacent(&options, 1, false));
    try testing.expectEqual(@as(?usize, 1), radio.adjacent(&options, 4, true));
    try testing.expectEqual(@as(?usize, 4), radio.adjacent(&options, 3, true));
    try testing.expectEqual(null, radio.adjacent(&options, options.len, true));
}

test "the only enabled option can be its own neighbor" {
    const options = [_]radio.Option{ .{ .enabled = false }, .{ .selected = true } };
    for ([_]bool{ true, false }) |forward| {
        try testing.expectEqual(@as(?usize, 1), radio.adjacent(&options, 1, forward));
        try testing.expectEqual(@as(?usize, 1), radio.adjacent(&options, 0, forward));
    }
}

test "empty and fully disabled lists have no enabled target" {
    const options = [_]radio.Option{.{ .enabled = false, .selected = true }};
    for ([_][]const radio.Option{ &.{}, &options }) |list| {
        try testing.expectEqual(null, radio.tabStop(list));
        try testing.expectEqual(null, radio.adjacent(list, 0, true));
        try testing.expectEqual(null, radio.adjacent(list, 0, false));
    }
}

test "indicator preserves fractional centering in a short row" {
    const boxes = radio.indicator(.{ .x = -2.5, .y = 4, .w = 80, .h = 11 });
    try testing.expectEqual(Rect{ .x = 7.5, .y = 2.5, .w = 14, .h = 14 }, boxes.ring);
    try testing.expectEqual(Rect{ .x = 11.5, .y = 6.5, .w = 6, .h = 6 }, boxes.dot);
}
