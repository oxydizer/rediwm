//! Shared badge/name/checkmark artwork for source-picker rows.
const ui = @import("ui");
const model = @import("model.zig");

pub fn row(renderer: *ui.paint.Renderer, width: f32, y: f32, h: f32, source: model.Source, selected: bool, enabled: bool, tokens: ui.theme.Theme) void {
    renderer.fillRect(16, y + 6, 36, h - 12, .{ .color = tokens.surface_hover, .radius = 5 });
    const label_w: f32 = @floatFromInt(ui.text.measureWidth(source.label, .manrope_heavy, tokens.font_size - 1, renderer.scale) catch 0);
    renderer.drawText(16 + @max(0, (36 - label_w) / 2), y, 36, h, .{ .content = source.label, .font_size = tokens.font_size - 1, .weight = 700, .color = tokens.window_fg });
    renderer.drawText(62, y, @max(0, width - 100), h, .{ .content = source.name, .font_size = tokens.font_size, .color = if (enabled) tokens.window_fg else tokens.dim });
    if (selected) renderer.drawIcon(width - 34, y + (h - 16) / 2, 16, 16, .{ .id = .checkmark, .color = tokens.accent });
}
