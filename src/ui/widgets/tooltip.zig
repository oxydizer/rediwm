//! The one tooltip: a small rounded card holding one or more lines of text. The
//! host decides when it shows and where it goes; this file says how big it is
//! and what it looks like. `paint` draws into any `Renderer`, and Cairo apps
//! reach it through `cairo.drawTooltip`.
const std = @import("std");
const Renderer = @import("../paint.zig").Renderer;
const Rect = @import("field.zig").Rect;

pub const radius: f32 = 8;
const metrics: @import("widget_toolkit").tooltip.Metrics = .{
    .padding_x = 10,
    .padding_y = 6,
    .line_height = 18,
    .width_slack = 4,
};

pub const Look = struct { fill: [4]f32, border: [4]f32, ink: [4]f32 };

/// The look over the host's own `surface` and `ink` colors. With `backed`, a
/// blur sits behind the card, so its fill lets that through.
pub fn look(surface: [4]f32, ink: [4]f32, accent: [4]f32, backed: bool) Look {
    var fill = surface;
    fill[3] = if (backed) 0.72 else 1;
    var border = accent;
    border[3] = 0.65;
    return .{ .fill = fill, .border = border, .ink = ink };
}

/// The card's width around text `text_width` wide, with a little slack so
/// rounding never cuts the last glyph.
pub fn width(text_width: f32) f32 {
    return metrics.width(text_width);
}

/// The widest text a card `card_width` wide holds.
pub fn textWidth(card_width: f32) f32 {
    return metrics.textWidth(card_width);
}

pub fn height(lines: usize) f32 {
    return metrics.height(lines);
}

pub fn paint(renderer: *Renderer, box: Rect, lines: []const []const u8, style: Look, font_size: f32) void {
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = style.fill, .radius = radius, .border_width = 1, .border_color = style.border });
    for (lines, 0..) |line, i| {
        const rect = metrics.lineRect(box, lines.len, i);
        renderer.drawText(rect.x, rect.y, rect.w, rect.h, .{ .content = line, .font_size = font_size, .color = style.ink });
    }
}

/// Breaks `text` (a name, so anywhere between characters) into lines that
/// `measure` says fit in `max_width`. Text past the last line is dropped.
pub fn wrap(text: []const u8, max_width: f64, lines: [][]const u8, context: anytype, measure: fn (@TypeOf(context), []const u8) f64) [][]const u8 {
    var count: usize = 0;
    var start: usize = 0;
    while (start < text.len and count < lines.len) {
        var end = nextCharacter(text, start);
        while (end < text.len) {
            const next = nextCharacter(text, end);
            if (measure(context, text[start..next]) > max_width) break;
            end = next;
        }
        lines[count] = text[start..end];
        count += 1;
        start = end;
    }
    return lines[0..count];
}

fn nextCharacter(text: []const u8, position: usize) usize {
    var at = @min(text.len, position + 1);
    while (at < text.len and text[at] & 0xc0 == 0x80) at += 1;
    return at;
}

pub const BlurRect = struct { x: i32, y: i32, w: i32, h: i32 };

/// Rectangles that stay inside a card's rounded outline, for a blur region.
pub fn blurRects(card_width: i32, card_height: i32) [9]BlurRect {
    // How far each 2 px band of a corner starts from the side.
    const insets = [4]i32{ 8, 3, 2, 1 };
    comptime std.debug.assert(radius == 2 * insets.len);
    var rects: [9]BlurRect = undefined;
    for (insets, 0..) |inset, band| {
        const y: i32 = @intCast(2 * band);
        rects[2 * band] = .{ .x = inset, .y = y, .w = card_width - 2 * inset, .h = 2 };
        rects[2 * band + 1] = .{ .x = inset, .y = card_height - y - 2, .w = card_width - 2 * inset, .h = 2 };
    }
    const corner: i32 = 2 * insets.len;
    rects[8] = .{ .x = 0, .y = corner, .w = card_width, .h = card_height - 2 * corner };
    return rects;
}
