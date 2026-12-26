//! Shared battery details: the same graph, state and health cards on each host.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const theme = ui.theme;
const paint = ui.paint;
const cards = @import("popup_cards.zig");

pub fn drawDetails(renderer: *paint.Renderer, state: @import("taskbar/battery.zig").State, palette: theme.Theme) void {
    const card_t = cards.cardPalette(palette);
    var pct: [16]u8 = undefined;
    const percent = if (state.percent) |percent_value| std.fmt.bufPrint(&pct, "{d}%", .{percent_value}) catch "" else "—";
    label(renderer, 24, 16, 100, 38, percent, 27, palette.window_fg, true);
    var estimate_buf: [192]u8 = undefined;
    const estimate = state.estimate(&estimate_buf);
    label(renderer, 125, if (estimate != null) 14 else 18, 220, if (estimate != null) 24 else 36, state.status(), 16, palette.window_dim, false);
    if (estimate) |value| label(renderer, 125, 38, 220, 20, value, 12, palette.window_dim, false);
    renderer.fillRect(20, 66, 328, 1, .{ .color = palette.border });
    ring(renderer, state.percent orelse 0);
    centered(renderer, 136, 52, percent, 36, palette.window_fg, true);
    centered(renderer, 190, 28, state.status(), 14, palette.window_dim, false);
    var health: [16]u8 = undefined;
    var capacity: [24]u8 = undefined;
    var cycles: [16]u8 = undefined;
    const values = [_][]const u8{
        if (state.health) |h| std.fmt.bufPrint(&health, "{d}%", .{h}) catch "" else i18n.tr("Unavailable"),
        if (state.full_wh) |full_wh| std.fmt.bufPrint(&capacity, "{d:.1} Wh", .{full_wh}) catch "" else i18n.tr("Unavailable"),
        if (state.cycles) |cycles_value| std.fmt.bufPrint(&cycles, "{d}", .{cycles_value}) catch "" else i18n.tr("Unavailable"),
    };
    for ([_][]const u8{ i18n.tr("Health"), i18n.tr("Full capacity"), i18n.tr("Cycles") }, values, 0..) |name, value, i| {
        const x: f32 = 20 + @as(f32, @floatFromInt(i)) * 112;
        if (palette.popup_card_bg != null) cards.card(renderer, x, 274, 104, 70) else renderer.fillRect(x, 274, 104, 70, .{ .color = palette.surface_hover, .radius = 9 });
        label(renderer, x + 10, 284, 90, 22, name, 12, card_t.window_dim, false);
        label(renderer, x + 10, 307, 90, 28, value, if (std.mem.eql(u8, value, i18n.tr("Unavailable"))) 11 else 19, card_t.window_fg, true);
    }
}

pub fn label(renderer: *paint.Renderer, x: f32, y: f32, w: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    renderer.drawText(x, y, w, h, .{ .content = value, .font_size = size, .color = color, .weight = if (bold) 700 else 400 });
}

fn centered(renderer: *paint.Renderer, y: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    const width = @import("ui").text.measureWidthF(value, if (bold) .manrope_bold else .manrope, size, renderer.scale) catch 0;
    label(renderer, (368 - width) / 2, y, width + 1, h, value, size, color, bold);
}

fn ring(renderer: *paint.Renderer, percent: u8) void {
    const color = if (percent <= 10) theme.global.danger else if (theme.global.popup_battery_ring) |color| color else if (percent <= 25) [4]f32{ 0.98, 0.8, 0.25, 1 } else [4]f32{ 32.0 / 255.0, 226.0 / 255.0, 157.0 / 255.0, 1 };
    for (0..@intCast(renderer.height)) |iy| {
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / renderer.scale - 168;
        if (@abs(y) > 96) continue;
        for (0..@intCast(renderer.width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / renderer.scale - 184;
            const distance = @abs(@sqrt(x * x + y * y) - 82) - 5;
            if (distance > 9) continue;
            const pixel = &renderer.pixels[iy * @as(usize, @intCast(renderer.width)) + ix];
            const coverage = std.math.clamp(0.5 - distance * renderer.scale, 0, 1);
            paint.blendPixel(pixel, .{ .r = 1, .g = 1, .b = 1, .a = 0.08 }, coverage);
            const angle = @mod(std.math.atan2(y, x) + std.math.pi / 2.0, 2 * std.math.pi);
            if (percent == 0 or angle > @as(f32, @floatFromInt(percent)) / 100 * (2 * std.math.pi)) continue;
            paint.blendPixel(pixel, .{ .r = color[0], .g = color[1], .b = color[2], .a = 0.12 }, std.math.clamp(1 - @max(0, distance) / 9, 0, 1));
            paint.blendPixel(pixel, .{ .r = color[0], .g = color[1], .b = color[2], .a = 1 }, coverage);
        }
    }
}
