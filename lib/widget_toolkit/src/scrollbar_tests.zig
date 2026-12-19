const std = @import("std");
const bar = @import("scrollbar.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "vertical thumb clamps to both ends and pages in viewport units" {
    const track: bar.Rect = .{ .x = 8, .y = 10, .w = 12, .h = 120 };
    const top = bar.Geometry.compute(.vertical, track, 5, 20, -1).?;
    const bottom = bar.Geometry.compute(.vertical, track, 5, 20, 16).?;
    try expectEqual(bar.Rect{ .x = 8, .y = 10, .w = 12, .h = 30 }, top.thumb);
    try expectEqual(100, bottom.thumb.y);
    try expectEqual(5, bar.press(top, 8, 40, 0).?.page);
    try expectEqual(10, bar.press(bottom, 8, 99, 15).?.page);
    try expect(bar.press(bottom, 8, 130, 15) == null);

    var drag: bar.Drag = .{};
    drag.begin(bottom, 10, 115, 15);
    try expect(drag.active);
    try expectEqual(10, drag.offsetAt(bottom, -50, 85));
    try expectEqual(0, drag.offsetAt(bottom, 10, 0));
    try expectEqual(15, drag.offsetAt(bottom, 10, 150));
    drag.end();
    try expect(!drag.active);
}

test "horizontal hits use half-open bounds and page targets stop at the ends" {
    const track: bar.Rect = .{ .x = 10, .y = 80, .w = 100, .h = 12 };
    const geometry = bar.Geometry.compute(.horizontal, track, 40, 100, 30).?;
    try expectEqual(bar.Rect{ .x = 40, .y = 80, .w = 40, .h = 12 }, geometry.thumb);
    try expectEqual(0, bar.press(geometry, 39, 80, 30).?.page);
    try expectEqual(bar.Press.grab, bar.press(geometry, 40, 80, 30).?);
    try expectEqual(60, bar.press(geometry, 80, 80, 30).?.page);
    try expect(bar.press(geometry, 40, 92, 30) == null);
    try expect(bar.press(geometry, 110, 80, 30) == null);
}

test "horizontal drag uses actual travel after enforcing minimum thumb length" {
    const track: bar.Rect = .{ .x = 10, .y = 80, .w = 124, .h = 12 };
    const geometry = bar.Geometry.compute(.horizontal, track, 1, 201, 100).?;
    try expectEqual(bar.min_thumb, geometry.thumb.w);
    try expectEqual(60, geometry.thumb.x);
    var drag: bar.Drag = .{};
    drag.begin(geometry, 65, 85, 100);
    try expectEqual(110, drag.offsetAt(geometry, 70, -100));
    try expectEqual(0, drag.offsetFor(geometry, 14));
    try expectEqual(200, drag.offsetFor(geometry, 116));
}

test "empty ranges hide the bar and a short track has no drag travel" {
    const track: bar.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 12 };
    try expect(bar.Geometry.compute(.horizontal, track, 1, 10, 0) == null);
    const short: bar.Rect = .{ .x = 0, .y = 0, .w = 12, .h = 12 };
    try expect(bar.Geometry.compute(.vertical, short, 0, 10, 0) == null);
    try expect(bar.Geometry.compute(.vertical, short, 10, 10, 0) == null);
    const geometry = bar.Geometry.compute(.vertical, short, 1, 10, 3).?;
    try expectEqual(short, geometry.thumb);
    var drag: bar.Drag = .{};
    drag.beginAt(4, 3);
    try expectEqual(3, drag.offsetFor(geometry, 900));
}
