//! Shared taskbar popup surfaces; controls still use the shared widgets.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const ui = @import("ui");
const glass = @import("glass.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;

pub fn configureGlass(effect: *?*glass.Effect, engine: ?*glass.Engine, node: *sn.Buffer, factor: f32) void {
    const tokens = ui.theme.global;
    if (!tokens.popup_blur) {
        glass.Effect.detach(effect.*);
        effect.* = null;
        return;
    }
    if (effect.* == null) effect.* = glass.Engine.attach(engine, node, &node.node, .panel);
    glass.Effect.configure(effect.*, tokens.popup_radius * factor, node.opacity);
}

pub fn background(renderer: *ui.paint.Renderer, buf: *PanelBuffer, width: f32, height: f32, tail: f32, tip: f32, top: bool) void {
    const palette = renderer.palette.?;
    var popup_bg = palette.popup_bg orelse palette.window_bg;
    if (palette.popup_bg == null) popup_bg[3] = 1;
    const border = palette.popup_border orelse palette.border_hover;
    // A glass panel uses one rounded footprint, matching the backdrop clip.
    renderer.fillRect(0, 0, width, height - (if (palette.popup_blur) @as(f32, 0) else tail), .{ .color = popup_bg, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
    if (palette.popup_blur) {
        // Soft light along the inside edge gives the glass a little depth.
        renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
        return;
    }
    for (0..@intCast(buf.height)) |iy| {
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / renderer.scale;
        if (y < height - tail - 1) continue;
        for (0..@intCast(buf.width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / renderer.scale;
            const distance = (@abs(x - tip) + y - height) / @sqrt(@as(f32, 2));
            const coverage = std.math.clamp(0.5 - distance * renderer.scale, 0, 1);
            if (coverage == 0) continue;
            const mix = (1 - std.math.clamp((-distance - 1) * renderer.scale + 0.5, 0, 1)) * border[3];
            buf.pixels[iy * @as(usize, @intCast(buf.width)) + ix] = (@import("color.zig").Straight{
                .r = popup_bg[0] * (1 - mix) + border[0] * mix,
                .g = popup_bg[1] * (1 - mix) + border[1] * mix,
                .b = popup_bg[2] * (1 - mix) + border[2] * mix,
                .a = coverage * popup_bg[3],
            }).argb();
        }
    }
    if (top) buf.flipVertical();
}

pub fn cardPalette(theme: ui.theme.Theme) ui.theme.Theme {
    var result = theme;
    result.window_fg = theme.popup_card_fg orelse theme.window_fg;
    result.fg = theme.popup_card_fg orelse theme.fg;
    result.window_dim = theme.popup_card_dim orelse theme.window_dim;
    result.dim = theme.popup_card_dim orelse theme.dim;
    result.faint = theme.popup_card_dim orelse theme.faint;
    if (theme.popup_card_bg != null) {
        result.surface_hover = theme.accent;
        result.surface_hover[3] = 0.18;
        result.border_soft = theme.popup_card_border orelse theme.border_soft;
    }
    return result;
}

pub fn card(renderer: *ui.paint.Renderer, x: f32, y: f32, w: f32, h: f32) void {
    const palette = renderer.palette.?;
    renderer.fillRect(x, y, w, h, .{
        .color = palette.popup_card_bg orelse palette.surface_hover,
        .radius = palette.popup_card_radius,
        .border_width = if (palette.popup_card_border != null) 1 else 0,
        .border_color = palette.popup_card_border orelse palette.border_soft,
    });
}
