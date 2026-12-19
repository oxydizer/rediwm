//! Tooltip card and line geometry in logical pixels. The host measures
//! and wraps the text, then places the card and paints each line.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const Metrics = struct {
    padding_x: f32,
    padding_y: f32,
    line_height: f32,
    /// Extra space for glyph rounding, available to text when wrapping.
    width_slack: f32,

    pub fn width(self: Metrics, text_width: f32) f32 {
        return text_width + 2 * self.padding_x + self.width_slack;
    }

    pub fn textWidth(self: Metrics, card_width: f32) f32 {
        return card_width - 2 * self.padding_x;
    }

    pub fn height(self: Metrics, lines: usize) f32 {
        return 2 * self.padding_y + self.line_height * @as(f32, @floatFromInt(lines));
    }

    /// A single line centers in the full card. Multiple lines stack from
    /// the top inset, even if the host gives the card extra height.
    pub fn lineRect(self: Metrics, card: Rect, lines: usize, index: usize) Rect {
        std.debug.assert(index < lines);
        return .{
            .x = card.x + self.padding_x,
            .y = if (lines == 1) card.y else card.y + self.padding_y + self.line_height * @as(f32, @floatFromInt(index)),
            .w = self.textWidth(card.w),
            .h = if (lines == 1) card.h else self.line_height,
        };
    }
};

test "tooltip keeps width slack available and stacks lines only for multiline cards" {
    const metrics: Metrics = .{ .padding_x = 5, .padding_y = 3, .line_height = 12, .width_slack = 2 };
    const card: Rect = .{ .x = 4, .y = 7, .w = metrics.width(20.5), .h = 40 };
    try std.testing.expectEqual(@as(f32, 32.5), card.w);
    try std.testing.expectEqual(@as(f32, 22.5), metrics.textWidth(card.w));
    try std.testing.expectEqual(@as(f32, 6), metrics.height(0));
    try std.testing.expectEqual(@as(f32, 30), metrics.height(2));
    try std.testing.expectEqual(Rect{ .x = 9, .y = 7, .w = 22.5, .h = 40 }, metrics.lineRect(card, 1, 0));
    try std.testing.expectEqual(Rect{ .x = 9, .y = 22, .w = 22.5, .h = 12 }, metrics.lineRect(card, 2, 1));
}
