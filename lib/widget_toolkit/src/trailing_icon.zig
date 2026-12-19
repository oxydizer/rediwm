//! A disclosure chevron or other trailing glyph in a single-line button.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const Layout = struct {
    icon: Rect,
    label_inset: f32,
};

/// Centered content keeps the full button width. Left-aligned labels stop
/// short of the icon by the host's standard gap, even with a leading icon.
pub fn layout(button: Rect, side: f32, padding: f32, gap: f32, left_aligned: bool) Layout {
    return .{
        .icon = .{
            .x = button.x + button.w - padding - side,
            .y = button.y + (button.h - side) / 2,
            .w = side,
            .h = side,
        },
        .label_inset = if (left_aligned) side + padding + gap else 0,
    };
}

test "a disclosure reserves the gap before its chevron at a fractional origin" {
    const button: Rect = .{ .x = 10.5, .y = 2.25, .w = 180, .h = 34 };
    const result = layout(button, 16, 13, 8, true);
    try std.testing.expectEqual(Rect{ .x = 161.5, .y = 11.25, .w = 16, .h = 16 }, result.icon);
    try std.testing.expectEqual(@as(f32, 37), result.label_inset);
    const centered = layout(button, 16, 13, 8, false);
    try std.testing.expectEqual(result.icon, centered.icon);
    try std.testing.expectEqual(@as(f32, 0), centered.label_inset);
}

test "a narrow button keeps its trailing anchor even when the label cannot fit" {
    const result = layout(.{ .x = 4, .y = 5, .w = 18, .h = 13 }, 14, 10, 7, true);
    try std.testing.expectEqual(Rect{ .x = -2, .y = 4.5, .w = 14, .h = 14 }, result.icon);
    try std.testing.expectEqual(@as(f32, 31), result.label_inset);
}
