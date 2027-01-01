//! Classic's logical circular switcher ornament geometry and arrow motion.
const std = @import("std");
const layout = @import("layout.zig");
const anim = @import("ui").anim;
pub const Metrics = struct { size: i32, x: i32, factor: f32, icon_size: i32, icon_x: i32, icon_y: i32 };
pub fn metrics(width: i32) Metrics {
    const size: i32 = @intFromFloat(@as(f32, @floatFromInt(width)) * 0.36 - 16);
    const x = @divTrunc(width - size, 2);
    const factor: f32 = @min(1, @as(f32, @floatFromInt(size)) / 210);
    const icon_side: i32 = @intFromFloat(52 * factor);
    return .{ .size = size, .x = x, .factor = factor, .icon_size = icon_side, .icon_x = @divTrunc(width - icon_side, 2), .icon_y = x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(size)) / 2 - 78 * factor)) };
}

pub const Badge = struct { x: i32, y: i32, diameter: f32, font_size: f32 };
pub fn badge(width: i32, sector: anytype) Badge {
    const factor: f32 = @max(0.75, @min(1, @as(f32, @floatFromInt(width)) / 600));
    const diameter: f32 = 22 * factor * 1.3;
    const half: f64 = diameter / 2;
    const arc = sector.arc;
    return .{ .x = sector.x + @as(i32, @intFromFloat(arc.center[0] + arc.axis[0] * arc.radii[0] - half)), .y = sector.y + @as(i32, @intFromFloat(arc.center[1] + arc.axis[1] * arc.radii[0] - half)), .diameter = diameter, .font_size = 11 * 1.3 * factor };
}

pub fn steer(angle: *anim.Anim, now: i64, total: usize, page: usize, hovered: ?usize, rotation: f64) void {
    const slots = layout.slotCount(total, page);
    const target = if (hovered != null and hovered.? / layout.page_size == page and slots > 0) layout.slotAngle(hovered.?, slots) - rotation else 0;
    const current: f64 = angle.to;
    const delta = @mod(target - current + std.math.pi, 2 * std.math.pi) - std.math.pi;
    const next: f32 = @floatCast(current + delta);
    if (next != angle.to) angle.retargetTo(now, next, anim.curveFor(.switcher_scroll));
}

pub const Arrow = struct { x: i32, y: i32, canvas: i32, off: f32, size: f32 };
pub fn arrow(width: i32, angle: f32) Arrow {
    const m = metrics(width);
    const diameter: f32 = @floatFromInt(m.size);
    const size = 28 * m.factor;
    const canvas: i32 = @intFromFloat(@ceil(size * 1.5));
    const radius = diameter / 2 - 2 * m.factor - size / 2;
    const center = @as(f32, @floatFromInt(m.x)) + diameter / 2;
    const half = @as(f32, @floatFromInt(canvas)) / 2;
    return .{ .x = @intFromFloat(@round(center + @sin(angle) * radius - half)), .y = @intFromFloat(@round(center - @cos(angle) * radius - half)), .canvas = canvas, .off = half - size / 2, .size = size };
}

const ui = @import("ui");
pub fn disc(r: *ui.paint.Renderer, x: f32, y: f32, d: f32, palette: ui.theme.Theme) void {
    const colors = palette.switcherColors();
    r.fillRect(x, y, d, d, .{ .color = colors.item_bg, .radius = d / 2, .border_width = 1, .border_color = colors.border });
}

pub fn badgeDisc(r: *ui.paint.Renderer, x: f32, y: f32, d: f32, palette: ui.theme.Theme) void {
    const colors = palette.switcherColors();
    r.fillRect(x, y, d, d, .{ .color = colors.selected_border, .radius = d / 2, .border_width = 1, .border_color = colors.item_bg });
}

pub fn icon(r: *ui.paint.Renderer, m: Metrics, palette: ui.theme.Theme, image: ?ui.paint.Image) void {
    const x: f32 = @floatFromInt(m.icon_x);
    const y: f32 = @floatFromInt(m.icon_y);
    const d: f32 = @floatFromInt(m.icon_size);
    const factor = d / 40;
    r.fillRect(x, y, d, d, .{ .color = palette.switcherColors().icon_bg, .radius = palette.switcher_icon_radius * factor });
    if (image) |app| r.drawImageSmooth(x + 3 * factor, y + 3 * factor, 34 * factor, 34 * factor, 0, app);
}

pub fn caption(r: *ui.paint.Renderer, x: f32, d: f32, y: f32, value: []const u8, size: f32, color: [4]f32) void {
    const left = @max(12, ui.paint.centeredTextX(0, d, value, size));
    r.drawText(x + left, x + y, d - left - 12, size + 8, .{ .content = value, .font_size = size, .color = color });
}

pub fn dots(r: *ui.paint.Renderer, x: f32, d: f32, factor: f32, groups: usize, page: usize, palette: ui.theme.Theme) void {
    if (groups <= layout.page_size) return;
    const pages = (groups + layout.page_size - 1) / layout.page_size;
    const shown = @min(5, pages);
    const first = @min(page -| 2, pages - shown);
    const colors = palette.switcherColors();
    for (0..shown) |i| {
        const dot_x = d / 2 + (@as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(shown - 1)) / 2) * 10 - 2;
        r.fillRect(x + dot_x, x + d / 2 + 52 * factor, 4, 4, .{ .radius = 2, .color = if (first + i == page) colors.selected_border else colors.dim });
    }
}
