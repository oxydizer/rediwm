//! Taskbar and dock picker input decisions. The presenter owns widget
//! hit testing, close callbacks, focus, pointer samples and painting.
const std = @import("std");

pub const Press = enum { dismiss, ignore, inspect };

pub fn press(box: anytype, x: f64, y: f64, button: u32) Press {
    if (x < @as(f64, @floatFromInt(box.x)) or x >= @as(f64, @floatFromInt(box.x + box.width)) or
        y < @as(f64, @floatFromInt(box.y)) or y >= @as(f64, @floatFromInt(box.y + box.height))) return .dismiss;
    return if (button == 0x110) .inspect else .ignore;
}

pub const Key = union(enum) { dismiss, activate, step: bool, ignore };

pub fn key(sym: u32) Key {
    return switch (sym) {
        0xff1b => .dismiss,
        0xff0d, 0xff8d, 0x20 => .activate,
        0xff52, 0xff54 => .{ .step = sym == 0xff54 },
        else => .ignore,
    };
}

pub const Selection = struct { selected: usize, first: usize };

/// An open picker has at least one row. Wrap and reveal only the new row.
pub fn step(current: ?usize, first: usize, visible: usize, count: usize, down: bool) Selection {
    const selected = if (current) |i| (i + if (down) @as(usize, 1) else count - 1) % count else if (down) 0 else count - 1;
    var start = first;
    if (selected < start) start = selected;
    if (selected >= start + visible) start = selected + 1 - visible;
    return .{ .selected = selected, .first = start };
}

/// Null keeps both hover and selection intact at the scroll limit.
/// Only a downward step needs the item count. Null steps toward the start.
pub fn scroll(first: usize, visible: usize, down_count: ?usize) ?usize {
    const next = if (down_count) |count| @min(first + 1, count - visible) else first -| 1;
    return if (next == first) null else next;
}

test "keyboard wraps, wheel clamps, and outside dismissal precedes button filtering" {
    try std.testing.expectEqual(Selection{ .selected = 6, .first = 4 }, step(null, 0, 3, 7, false));
    try std.testing.expectEqual(Selection{ .selected = 0, .first = 0 }, step(6, 4, 3, 7, true));
    try std.testing.expect(scroll(4, 3, 7) == null);
    try std.testing.expect(scroll(4, 3, null) == 3);
    const box = .{ .x = @as(i32, -40), .y = @as(i32, 10), .width = @as(i32, 40), .height = @as(i32, 90) };
    try std.testing.expect(press(box, 0, 10, 0x111) == .dismiss);
    try std.testing.expect(press(box, -40, 10, 0x111) == .ignore);
    try std.testing.expect(press(box, -40, 10, 0x110) == .inspect);
}
