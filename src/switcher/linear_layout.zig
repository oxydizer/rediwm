// Logical linear window-card metrics, shared by Classic and Clint.
// Clint's initial keyboard-only viewport keeps whole cards visible without
// animations; Classic retains its existing fractional scrolling/clip path.
const std = @import("std");

pub const card_width = 224;
pub const card_height = 220;
pub const stride = 244;
pub const panel_height = 284;
pub const margin = 16;
pub const card_top = 28;
pub const max_width = 1500;

pub const Viewport = struct {
    width: i32,
    height: i32,
    first: usize,
    count: usize,

    pub fn x(self: Viewport, index: usize) i32 {
        std.debug.assert(index < self.count);
        return margin + @as(i32, @intCast(index)) * stride;
    }
};

pub fn viewport(work_width: i32, work_height: i32, total: usize, selected: usize) ?Viewport {
    if (total == 0 or selected >= total or work_height < panel_height or work_width < card_width + 4 * margin) return null;
    const limit = @min(max_width, work_width - 2 * margin);
    const capacity: usize = @intCast(1 + @divTrunc(limit - 2 * margin - card_width, stride));
    const count = @min(capacity, total);
    const first = @min(selected -| (count / 2), total - count);
    return .{
        .width = 2 * margin + card_width + @as(i32, @intCast(count - 1)) * stride,
        .height = panel_height,
        .first = first,
        .count = count,
    };
}

test "linear switcher viewport bounds whole cards and keeps selection visible" {
    try std.testing.expect(viewport(287, 900, 5, 0) == null);
    try std.testing.expect(viewport(1200, 283, 5, 0) == null);
    const one = viewport(288, 284, 100, 99).?;
    try std.testing.expectEqual(@as(i32, 256), one.width);
    try std.testing.expectEqual(@as(usize, 99), one.first);
    try std.testing.expectEqual(@as(usize, 1), one.count);
    for (0..20) |selected| {
        const v = viewport(1920, 1200, 20, selected).?;
        try std.testing.expect(v.width <= max_width and v.first <= selected and selected < v.first + v.count);
        try std.testing.expectEqual(v.width - margin, v.x(v.count - 1) + card_width);
    }
}
