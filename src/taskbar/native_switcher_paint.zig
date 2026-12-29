//! Linear Classic-sized switcher cards without any client pixel inspection.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const layout = @import("../switcher/linear_layout.zig");

pub fn paint(_: ?*anyopaque, rows: [*c]const native.struct_desktop_window, count: usize, total: usize, selected: usize, width: i32, height: i32, raw: [*c]u32) callconv(.c) bool {
    if (rows != null and count > 0 and rows[0].sector != null) {
        if (raw == null or width != height or width < 360 or width > 720 or count > 128) return false;
        const pixels = raw[0..@as(usize, @intCast(width * height))];
        @memset(pixels, 0);
        var r = ui.paint.Renderer.init(pixels, @intCast(width), @intCast(height), 1);
        const palette = ui.theme.shellPalette();
        r.palette = palette;
        const colors = palette.switcherColors();
        const d: f32 = @floatFromInt(width);
        if (rows[0].sector.*.background) {
            const bg = palette.window_bg;
            r.fillRect(4, 4, d - 8, d - 8, .{ .color = .{ bg[0], bg[1], bg[2], 1 }, .radius = d / 2, .border_width = 1, .border_color = colors.border });
        }
        const hub = @floor(d * 0.36 - 16);
        const x = @floor((d - hub) / 2);
        r.fillRect(x, x, hub, hub, .{ .color = colors.item_bg, .radius = hub / 2, .border_width = 1, .border_color = colors.border });
        for (rows[0..count]) |row| if (row.active) {
            r.drawTextCentered(x + 8, d / 2 - 22, hub - 16, 20, .{ .content = if (row.title != null) std.mem.span(row.title) else "", .font_size = palette.switcher_title_size, .color = colors.fg });
            r.drawTextCentered(x + 8, d / 2 + 2, hub - 16, 20, .{ .content = if (row.app_id != null) std.mem.span(row.app_id) else "", .font_size = palette.switcher_app_size, .color = colors.dim });
            break;
        };
        return true;
    }
    if (rows == null or raw == null or count == 0 or count > 128 or total < count or selected >= total or width <= 0 or width > layout.max_width or height != layout.panel_height) return false;
    const view = layout.sampled(width, total, rows[0].switcher_offset) orelse return false;
    if (view.count != count) return false;
    const pixels = raw[0 .. @as(usize, @intCast(width)) * @as(usize, @intCast(height))];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, @intCast(width), @intCast(height), 1);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    const colors = palette.switcherColors();
    renderer.fillRect(0, 0, @floatFromInt(width), @floatFromInt(height), .{ .color = colors.bg, .radius = palette.switcher_radius, .border_width = 1, .border_color = colors.border });
    const card_w = @as(f32, @floatFromInt(layout.card_width));
    const y = @as(f32, @floatFromInt(layout.card_top));
    renderer.clip = .{ .x = layout.margin, .y = 0, .w = @floatFromInt(width - 2 * layout.margin), .h = layout.panel_height };
    for (rows[0..count], 0..) |row, i| {
        const x: f32 = @floatFromInt(view.x(i));
        renderer.fillRect(x, y, card_w, 156, .{ .color = colors.item_bg, .radius = palette.switcher_item_radius, .border_width = if (row.active) 2 else 1, .border_color = if (row.active) colors.selected_border else colors.item_border });
        renderer.drawIcon(x + 92, y + 54, 40, 40, .{ .id = .generic, .color = if (row.minimized) colors.dim else colors.fg });
        renderer.drawText(x + 8, y + 174, card_w - 16, 24, .{ .content = if (row.title != null) std.mem.span(row.title) else "", .font_size = palette.switcher_title_size, .color = colors.fg });
        renderer.drawText(x + 8, y + 200, card_w - 16, 20, .{ .content = if (row.app_id != null) std.mem.span(row.app_id) else "", .font_size = palette.switcher_app_size, .color = colors.dim });
    }
    renderer.clip = null;
    var buf: [40]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{d} / {d}", .{ selected + 1, total }) catch return false;
    renderer.drawTextCentered(0, 258, @floatFromInt(width), 20, .{ .content = label, .font_size = 12, .color = colors.dim });
    return true;
}

test "native visual switcher raster changes selected card and clears its transparent corners" {
    const width = 2 * layout.margin + layout.card_width + layout.stride;
    const height = layout.panel_height;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(u32, width * height);
    defer allocator.free(pixels);
    const before = try allocator.alloc(u32, pixels.len);
    defer allocator.free(before);
    var rows = [_]native.struct_desktop_window{
        .{ .id = 1, .active = true, .title = @constCast("Editor"), .app_id = @constCast("org.example.Editor") },
        .{ .id = 2, .minimized = true, .title = @constCast("Terminal"), .app_id = @constCast("org.example.Terminal") },
    };
    @memset(pixels, 0xffffffff);
    try std.testing.expect(paint(null, &rows, 2, 2, 0, width, height, pixels.ptr));
    try std.testing.expect(pixels[0] != 0xffffffff and pixels[height / 2 * width + width / 2] != 0);
    @memcpy(before, pixels);
    rows[0].active = false;
    rows[1].active = true;
    for (&rows) |*row| row.switcher_offset = layout.stride;
    try std.testing.expect(paint(null, &rows, 2, 2, 1, width, height, pixels.ptr));
    var changed = false;
    for (layout.card_top..layout.card_top + 156) |y| {
        const start = y * width + layout.margin;
        if (!std.mem.eql(u32, before[start..][0..layout.card_width], pixels[start..][0..layout.card_width])) changed = true;
    }
    try std.testing.expect(changed);
    try std.testing.expect(!paint(null, &rows, 2, 2, 2, width, height, pixels.ptr));
}
