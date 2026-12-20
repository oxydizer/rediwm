//! Tooltip wrapping and card geometry in logical pixels. The host measures
//! text, places the card and paints each line.
const std = @import("std");
const nextBoundary = @import("text_area.zig").nextBoundary;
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

/// Breaks `text` (a name, so anywhere between characters) into lines that
/// `measure` says fit in `max_width`. Text past the last line is dropped.
pub fn wrap(text: []const u8, max_width: f64, lines: [][]const u8, context: anytype, measure: fn (@TypeOf(context), []const u8) f64) [][]const u8 {
    var count: usize = 0;
    var start: usize = 0;
    while (start < text.len and count < lines.len) {
        var end = nextBoundary(text, start);
        while (end < text.len) {
            const next = nextBoundary(text, end);
            if (measure(context, text[start..next]) > max_width) break;
            end = next;
        }
        lines[count] = text[start..end];
        count += 1;
        start = end;
    }
    return lines[0..count];
}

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

test "wrapping keeps UTF-8 characters intact and respects caller storage" {
    const measure = struct {
        fn width(unit: f64, text: []const u8) f64 {
            return unit * @as(f64, @floatFromInt(std.unicode.utf8CountCodepoints(text) catch unreachable));
        }
    }.width;
    const unit: f64 = 7.25;
    const name = "é雪🌱.txt";
    var storage: [2][]const u8 = undefined;
    const fit = wrap(name, 2 * unit, &storage, unit, measure);
    try std.testing.expectEqual(2, fit.len);
    try std.testing.expectEqualStrings("é雪", fit[0]);
    try std.testing.expectEqualStrings("🌱.", fit[1]);
    const narrow = wrap(name, 0, &storage, unit, measure);
    try std.testing.expectEqualStrings("é", narrow[0]);
    try std.testing.expectEqualStrings("雪", narrow[1]);
    try std.testing.expectEqual(0, wrap("", 100, &storage, unit, measure).len);
    try std.testing.expectEqual(0, wrap(name, 100, storage[0..0], unit, measure).len);
}
