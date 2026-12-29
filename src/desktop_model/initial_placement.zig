//! Logical placement arithmetic. The host chooses the output and maps
//! layout coordinates into world coordinates before applying modal bounds.
const std = @import("std");

pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { width: i32, height: i32 };

pub fn explicit(usable: anytype, size: Size, center: bool, x: ?i32, y: ?i32) ?Point {
    if (center) return .{
        .x = usable.x + @divTrunc(usable.width - size.width, 2),
        .y = usable.y + @divTrunc(usable.height - size.height, 2),
    };
    if (x == null and y == null) return null;
    return .{ .x = usable.x + (x orelse 0), .y = usable.y + (y orelse 0) };
}

pub fn cascade(origin: Point, count: usize) Point {
    const offset = @mod(@as(i32, @intCast(count)) * 30, 240);
    return .{ .x = origin.x + 50 + offset, .y = origin.y + 50 + offset };
}

pub fn child(owner: Point) Point {
    return .{ .x = owner.x + 30, .y = owner.y + 30 };
}

pub fn modal(owner: Point, extent: Size, size: Size, low: anytype, high: anytype) Point {
    return .{
        .x = clampSpan(owner.x + @divTrunc(extent.width - size.width, 2), low.x, high.x, size.width),
        .y = clampSpan(owner.y + @divTrunc(extent.height - size.height, 2), low.y, high.y, size.height),
    };
}

/// `pos` moved so that `len` from it fits between `lo` and `hi`, or to `lo`
/// when it cannot.
fn clampSpan(pos: i32, low: f64, high: f64, len: i32) i32 {
    const min: i32 = @intFromFloat(@round(low));
    const max: i32 = @max(min, @as(i32, @intFromFloat(@round(high))) - len);
    return std.math.clamp(pos, min, max);
}

test "explicit center wins over offsets and oversized dialogs anchor to the lower bound" {
    const t = std.testing;
    const usable = .{ .x = @as(i32, -1280), .y = @as(i32, 20), .width = @as(i32, 1279), .height = @as(i32, 721) };
    const size: Size = .{ .width = 400, .height = 300 };
    try t.expectEqual(Point{ .x = -841, .y = 230 }, explicit(usable, size, true, 2, 7).?);
    try t.expectEqual(Point{ .x = -1280, .y = 27 }, explicit(usable, size, false, null, 7).?);
    try t.expect(explicit(usable, size, false, null, null) == null);
    const origin: Point = .{ .x = -100, .y = 5 };
    try t.expectEqual(cascade(origin, 0), cascade(origin, 8));
    try t.expectEqual(Point{ .x = -70, .y = 35 }, child(origin));
    const low = .{ .x = -120.5, .y = 13.75 };
    const high = .{ .x = 90.2, .y = 200.5 };
    try t.expectEqual(Point{ .x = -121, .y = 14 }, modal(origin, size, size, low, high));
}
