const std = @import("std");

/// The elapsed-time slot shrinks to the size of one icon. Keep the stop/close
/// slot and the gap fixed, so the hit rectangles follow the visible controls.
pub fn completionWidth(icon_width: i32, duration_width: i32, gap: i32, progress: f32) i32 {
    const p = std.math.clamp(progress, 0, 1);
    const difference: f32 = @floatFromInt(@max(0, duration_width - icon_width));
    const first = icon_width + @as(i32, @intFromFloat(@round(difference * (1 - p))));
    return first + gap + icon_width;
}

test "completion width contracts from duration to two icons" {
    try std.testing.expectEqual(@as(i32, 90), completionWidth(30, 56, 4, 0));
    try std.testing.expectEqual(@as(i32, 77), completionWidth(30, 56, 4, 0.5));
    try std.testing.expectEqual(@as(i32, 64), completionWidth(30, 56, 4, 1));
    try std.testing.expectEqual(@as(i32, 64), completionWidth(30, 20, 4, 0));
    try std.testing.expectEqual(@as(i32, 64), completionWidth(30, 56, 4, 2));
}
