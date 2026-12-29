//! Classic popup placement and slide geometry, independent of scene nodes.
//! The host still determines output bounds, reservation, auto-hide and timing.
const std = @import("std");

pub fn excludeTaskbarStrip(box: anytype, position: anytype, reserved: i32) @TypeOf(box) {
    var result = box;
    switch (position) {
        .left => result.x += reserved,
        .top => result.y += reserved,
        .right, .bottom => {},
    }
    if (position == .left or position == .right) {
        result.width = @max(1, result.width - reserved);
    } else {
        result.height = @max(1, result.height - reserved);
    }
    return result;
}

pub fn sideTaskbarPopup(bounds: anytype, position: anytype, trigger_y: i32, width: i32, height: i32, gap: i32) ?@TypeOf(bounds) {
    if (position != .left and position != .right) return null;
    return .{
        .x = if (position == .left) bounds.x + @min(gap, @max(0, bounds.width - width)) else @max(bounds.x, bounds.x + bounds.width - width - gap),
        .y = std.math.clamp(trigger_y - @divTrunc(height, 2), bounds.y, @max(bounds.y, bounds.y + bounds.height - height)),
        .width = width,
        .height = height,
    };
}

pub fn taskbarPopupY(box: anytype, position: anytype, height: i32, gap: i32) i32 {
    return if (position == .top) box.y + gap else @max(box.y, box.y + box.height - height - gap);
}

/// The Wi-Fi and transfer/notification panels center by the half-difference.
/// Do not replace this with separately rounded halves (odd pixel widths).
pub fn centeredLeft(anchor_x: i32, anchor_w: i32, panel_w: i32, output_x: i32, output_w: i32, margin: i32) i32 {
    return std.math.clamp(anchor_x + @divTrunc(anchor_w - panel_w, 2), output_x + margin, @max(output_x + margin, output_x + output_w - panel_w - margin));
}

pub fn panelTip(anchor_x: i32, anchor_w: i32, left: i32, factor: f32, logical_width: f32) f32 {
    return std.math.clamp(@as(f32, @floatFromInt(anchor_x + @divTrunc(anchor_w, 2) - left)) / factor, 24, logical_width - 24);
}

pub fn slideOffset(progress: f32, slide_distance: f32) i32 {
    const clamped = std.math.clamp(progress, 0, 1);
    return @intFromFloat(@round((1 - clamped) * slide_distance));
}

pub fn taskbarSlide(progress: f32, distance: f32, position: anytype) [2]i32 {
    const offset = slideOffset(progress, distance);
    return switch (position) {
        .top => .{ 0, -offset },
        .bottom => .{ 0, offset },
        .left => .{ -offset, 0 },
        .right => .{ offset, 0 },
    };
}

test "Classic strip, inward placement and slide for four edges" {
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const Position = enum { top, bottom, left, right };
    const bounds: Box = .{ .x = -500, .y = 100, .width = 640, .height = 400 };
    try std.testing.expectEqual(Box{ .x = -460, .y = 100, .width = 600, .height = 400 }, excludeTaskbarStrip(bounds, Position.left, 40));
    try std.testing.expectEqual(Box{ .x = -500, .y = 140, .width = 640, .height = 360 }, excludeTaskbarStrip(bounds, Position.top, 40));
    try std.testing.expectEqual(Box{ .x = -500, .y = 100, .width = 600, .height = 400 }, excludeTaskbarStrip(bounds, Position.right, 40));
    try std.testing.expectEqual(Box{ .x = -500, .y = 100, .width = 640, .height = 360 }, excludeTaskbarStrip(bounds, Position.bottom, 40));
    try std.testing.expectEqual(Box{ .x = -488, .y = 100, .width = 180, .height = 210 }, sideTaskbarPopup(bounds, Position.left, 10, 180, 210, 12).?);
    try std.testing.expectEqual(Box{ .x = -52, .y = 290, .width = 180, .height = 210 }, sideTaskbarPopup(bounds, Position.right, 900, 180, 210, 12).?);
    try std.testing.expect(sideTaskbarPopup(bounds, Position.top, 100, 180, 210, 12) == null);
    try std.testing.expectEqual(@as(i32, 112), taskbarPopupY(bounds, Position.top, 210, 12));
    try std.testing.expectEqual(@as(i32, 278), taskbarPopupY(bounds, Position.bottom, 210, 12));
    try std.testing.expectEqual([2]i32{ -10, 0 }, taskbarSlide(0.5, 20, Position.left));
    try std.testing.expectEqual([2]i32{ 0, -10 }, taskbarSlide(0.5, 20, Position.top));
    try std.testing.expectEqual([2]i32{ 10, 0 }, taskbarSlide(0.5, 20, Position.right));
    try std.testing.expectEqual([2]i32{ 0, 10 }, taskbarSlide(0.5, 20, Position.bottom));
    try std.testing.expectEqual(@as(i32, 99), centeredLeft(100, 5, 8, 0, 500, 12));
    try std.testing.expectEqual(@as(f32, 24), panelTip(100, 5, 99, 1, 420));
}
