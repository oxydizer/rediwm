//! Theme-aware parts for standalone app-kit forms.
const kit = @import("app_kit");
const ui = kit.ui;
const cairo = ui.cairo;
const form = @import("utility.zig");
const Panel = form.Panel;
const Part = Panel.Part;
const box = form.box;
const Rect = form.Rect;
const Icon = ui.layout.IconId;
const Color = [4]f32;
pub fn number(value: usize) f32 {
    return @floatFromInt(value);
}
pub fn accent() Color {
    return ui.theme.shellPalette().accent;
}
pub fn fade(color: Color, factor: f32) Color {
    var result = color;
    result[3] *= factor;
    return result;
}
pub fn muted() Color {
    return fade(ui.theme.global.window_fg, 0.72);
}
pub fn icon(x: f32, cy: f32, size: f32, id: Icon, color: Color) Part {
    return .{ .area = box(x, cy - size / 2, size, size), .kind = .{ .icon = .{ .id = id, .color = color } } };
}
pub fn rect(area: Rect, color: Color, border: Color, radius: f32) Part {
    return .{ .area = area, .kind = .{ .rect = .{ .color = color, .border_color = border, .border_width = 1, .radius = radius } } };
}
pub fn badge(area: Rect, color: Color) Part {
    return rect(area, fade(color, 0.12), fade(color, 0.55), 7);
}
pub fn text(area: Rect, content: []const u8, color: Color, bold: bool) Part {
    return .{ .area = area, .kind = .{ .text = .{ .content = content, .color = color, .font_size = cairo.textSize(), .weight = if (bold) 700 else 400 } } };
}
pub fn detail(area: Rect, content: []const u8) Part {
    var item = text(area, content, muted(), false);
    item.kind.text.font_size = cairo.statusSize();
    return item;
}
pub fn put(panel: *Panel, part: Part) void {
    panel.visual(part.area, part.kind);
}
pub fn line(panel: *Panel, area: Rect) void {
    panel.visual(area, .{ .rect = .{ .color = ui.theme.global.app_divider } });
}
pub fn card(panel: *Panel, area: Rect) void {
    const theme = ui.theme.global;
    put(panel, rect(area, theme.app_item, theme.app_divider, 8));
}
