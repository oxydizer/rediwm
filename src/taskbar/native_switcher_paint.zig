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
            r.fillRect(4, 4, d - 8, d - 8, .{ .color = .{ bg[0], bg[1], bg[2], bg[3] * rows[0].sector.*.fade }, .radius = d / 2, .border_width = 1, .border_color = colors.border });
        }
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

/// An app's icon, or null. One still loading is painted once it is ready.
fn readyIcon(host: *@import("../native_desktop.zig").Host, app: []const u8, size: f32) ?@import("../icon_service.zig").Entry {
    const name = @import("../server/icons.zig").iconNameForEntries(host.bar.catalog, app);
    const lookup: @import("../icon_service.zig").Lookup = if (host.icon_service) |service| service.request(name, @intFromFloat(@ceil(size))) else .missing;
    host.switcher_icon_pending = lookup == .pending;
    return if (lookup == .ready) lookup.ready else null;
}

/// Foreground above retained sectors, rasterized at the selected head's
/// physical density. Borrow only the catalog entry for this synchronous draw.
pub fn paintHub(context: ?*anyopaque, rows: [*c]const native.struct_desktop_window, count: usize, width: c_int, raw: [*c]u32, w: c_int, h: c_int, scale: f32) callconv(.c) bool {
    if (rows == null or count == 0 or count > 128 or width < 360 or width > 720 or raw == null or w <= 0 or h <= 0) return false;
    const host = @import("../native_desktop.zig").Host.from(context);
    const hub = @import("../switcher/hub.zig");
    const i18n = @import("i18n");
    const pixels = raw[0 .. @as(usize, @intCast(w)) * @as(usize, @intCast(h))];
    @memset(pixels, 0);
    var r = ui.paint.Renderer.init(pixels, w, h, scale);
    const palette = ui.theme.shellPalette();
    r.palette = palette;
    const colors = palette.switcherColors();
    const m = hub.metrics(width);
    const x: f32 = @floatFromInt(m.x);
    const d: f32 = @floatFromInt(m.size);
    const text_scale = @max(0.85, m.factor);
    hub.disc(&r, x, x, d, palette);
    for (rows[0..count]) |row| {
        const s = row.sector.*;
        if (!s.hub) continue;
        const app = if (row.app_id != null) std.mem.span(row.app_id) else "";
        const entry = readyIcon(host, app, 40 * scale);
        hub.icon(&r, m, palette, if (entry) |e| .{ .pixels = e.pixels, .width = e.size, .height = e.size } else null);
        if (entry == null) {
            const k = @as(f32, @floatFromInt(m.icon_size)) / 40;
            r.drawIcon(@as(f32, @floatFromInt(m.icon_x)) + 5 * k, @as(f32, @floatFromInt(m.icon_y)) + 5 * k, 30 * k, 30 * k, .{ .id = .generic, .color = colors.fg });
        }
        hub.caption(&r, x, d, d / 2 - 22 * m.factor, if (row.title != null) std.mem.span(row.title) else "", palette.switcher_title_size * text_scale, colors.fg);
        var workspace_buf: [128]u8 = undefined;
        const workspace = if (s.workspace != 0) i18n.fmt(&workspace_buf, i18n.tr("Workspace {n}"), .{ .n = s.workspace }) catch "" else i18n.tr("Window");
        hub.caption(&r, x, d, d / 2 + 2 * m.factor, workspace, palette.switcher_app_size * text_scale, colors.dim);
        var count_buf: [64]u8 = undefined;
        const counter = std.fmt.bufPrint(&count_buf, "{d} / {d}", .{ s.member + 1, s.members }) catch "";
        hub.caption(&r, x, d, d / 2 + 24 * m.factor, counter, palette.switcher_app_size * text_scale, colors.fg);
        hub.dots(&r, x, d, m.factor, s.groups, s.page, palette);
        break;
    }
    for (rows[0..count]) |row| {
        const s = row.sector.*;
        if (!row.active or s.members < 2) continue;
        const b = hub.badge(width, s);
        const bx: f32 = @floatFromInt(b.x);
        const by: f32 = @floatFromInt(b.y);
        hub.badgeDisc(&r, bx, by, b.diameter, palette);
        var buf: [8]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d}", .{s.members}) catch "";
        const tw = ui.text.measureWidthF(label, .manrope_heavy, b.font_size, scale) catch b.diameter;
        const th = b.font_size + 6;
        r.drawText(bx + (b.diameter - tw) / 2, by + (b.diameter - th) / 2, tw + 4, th, .{ .content = label, .font_size = b.font_size, .weight = 700, .color = palette.on_accent });
    }
    const angle = rows[0].sector.*.arrow;
    const a = hub.arrow(width, angle);
    r.drawIcon(@as(f32, @floatFromInt(a.x)) + a.off, @as(f32, @floatFromInt(a.y)) + a.off, a.size, a.size, .{ .id = .caret_up, .rotation = angle, .color = colors.selected_border });
    return true;
}

/// Cover Flow: the selected window's icon, title and app, as Classic's label.
pub fn paintLabel(context: ?*anyopaque, row: [*c]const native.struct_desktop_window, width: c_int, raw: [*c]u32, w: c_int, h: c_int, scale: f32) callconv(.c) bool {
    if (row == null or raw == null or width <= 0 or w <= 0 or h <= 0) return false;
    const flow = @import("../switcher/cover_flow_layout.zig");
    const pixels = raw[0 .. @as(usize, @intCast(w)) * @as(usize, @intCast(h))];
    @memset(pixels, 0);
    var r = ui.paint.Renderer.init(pixels, w, h, scale);
    const palette = ui.theme.shellPalette();
    r.palette = palette;
    const colors = palette.switcherColors();
    const wide: f32 = @floatFromInt(width);
    const app = if (row.*.app_id != null) std.mem.span(row.*.app_id) else "";
    const x = (wide - flow.icon_size) / 2;
    r.fillRect(x, 0, flow.icon_size, flow.icon_size, .{ .color = colors.icon_bg, .radius = palette.switcher_icon_radius });
    if (readyIcon(@import("../native_desktop.zig").Host.from(context), app, flow.icon_size * scale)) |e| {
        r.drawImageSmooth(x + 3, 3, 34, 34, 0, .{ .pixels = e.pixels, .width = e.size, .height = e.size });
    } else r.drawIcon(x + 5, 5, 30, 30, .{ .id = .generic, .color = colors.fg });
    const top = flow.icon_size + flow.label_gap;
    r.drawTextCentered(0, top, wide, 26, .{ .content = if (row.*.title != null) std.mem.span(row.*.title) else "", .font_size = palette.switcher_title_size, .color = colors.fg });
    r.drawTextCentered(0, top + 28, wide, 22, .{ .content = app, .font_size = palette.switcher_app_size, .color = colors.dim });
    return true;
}
