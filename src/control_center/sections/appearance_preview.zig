//! A small native window sample drawn with current theme tokens.

const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const Widget = ui.layout.Widget;
const Renderer = ui.paint.Renderer;

pub fn widget() Widget {
    return .{
        .name = "window_preview",
        .kind = .container,
        .height = .{ .fixed = 124 },
        .underlay = .{ .owner = null, .paint = paint },
    };
}

fn paint(_: ?*anyopaque, preview: *const Widget, renderer: *Renderer) void {
    const tokens = ui.theme.global;
    const colors = renderer.palette orelse panel.palette();
    const inset = panel.metrics.row_gap;
    const width = @min(320, preview.computed_width - inset * 2);
    if (width < 120) return;
    const x = preview.computed_x + (preview.computed_width - width) / 2;
    const y = preview.computed_y + inset;
    const height = preview.computed_height - inset * 3;
    const radius = @min(height / 2, tokens.radius);
    const title_height = std.math.clamp(tokens.chrome_height, 26, height - 22);
    const shadow = @min(10, tokens.shadow_size / 3);
    if (shadow > 0) {
        var shade = tokens.shadow;
        shade[3] *= 0.55;
        renderer.fillRect(x - shadow / 2, y + @min(shadow, tokens.shadow_offset_y / 2), width + shadow, height + shadow / 2, .{ .color = shade, .radius = radius + shadow / 2 });
    }
    renderer.fillRect(x, y, width, height, .{ .color = tokens.window_bg, .radius = radius, .border_width = @min(tokens.window_border_width, 3), .border_color = tokens.window_border });
    if (tokens.border_glow_enabled and tokens.border_glow_depth > 0) {
        const depth = @min(tokens.border_glow_depth, 2);
        const glow_width = @min(tokens.border_glow_length, width * 0.45);
        renderer.fillRect(x + radius, y, glow_width, depth, .{ .color = tokens.border_glow, .radius = depth / 2 });
    }
    const icon: f32 = 14;
    const control_gap = std.math.clamp(tokens.chrome_control_gap, 0, 24);
    const icon_y = y + (title_height - icon) / 2;
    const close_x = x + width - inset - icon;
    renderer.drawIcon(close_x, icon_y, icon, icon, .{ .id = .close, .color = colors.accent });
    renderer.drawIcon(close_x - icon - control_gap, icon_y, icon, icon, .{ .id = .squares, .color = colors.fg });
    renderer.drawText(x + inset, y, @max(0, width - icon * 2 - control_gap - inset * 3), title_height, .{ .content = i18n.tr("Window preview"), .font_size = panel.metrics.control_size, .weight = panel.metrics.label_weight, .color = colors.fg });
    const body_y = y + title_height;
    renderer.fillRect(x + inset, body_y, width - inset * 2, 1, .{ .color = colors.border_soft });
    renderer.fillRect(x + inset * 2, body_y + inset, width * 0.27, @min(18, height - title_height - inset), .{ .color = colors.sidebarSelected(), .radius = colors.radius });
}
