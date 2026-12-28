//! Settings inspection describes the content area. The compositor has only
//! the committed logical window geometry and must not scale a CSD titlebar
//! into the application's widget coordinates.
const std = @import("std");

pub fn bodyBox(box: anytype, titlebar: i32) ?@TypeOf(box) {
    if (titlebar < 0 or box.width <= 0 or box.height <= titlebar) return null;
    var body = box;
    body.y = std.math.add(i32, body.y, titlebar) catch return null;
    body.height -= titlebar;
    return body;
}

test "native read IPC Settings body uses logical origin and excludes CSD titlebar" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const box: Box = .{ .x = -1200, .y = -48, .width = 960, .height = 672 };
    try t.expectEqual(Box{ .x = -1200, .y = -16, .width = 960, .height = 640 }, bodyBox(box, 32).?);
    try t.expectEqual(Box{ .x = -1200, .y = -2, .width = 960, .height = 626 }, bodyBox(box, 46).?);
    try t.expectEqual(Box{ .x = -1200, .y = 16, .width = 960, .height = 608 }, bodyBox(box, 64).?);
    try t.expectEqual(box, bodyBox(box, 0).?);
    try t.expect(bodyBox(box, -1) == null);
    try t.expect(bodyBox(box, 672) == null);
    try t.expect(bodyBox(Box{ .x = 0, .y = std.math.maxInt(i32), .width = 10, .height = 50 }, 32) == null);
}
