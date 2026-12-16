//! Layout and tooltips for the status bar's duplicate search criteria.
const std = @import("std");
const App = @import("app.zig").App;
const Rect = @import("header.zig").Rect;
const Kind = @import("search_filters.zig").Kind;
const c = @import("c_gfx");
const ui = @import("ui");
const cairo = ui.cairo;
const tooltip = ui.widgets.tooltip;
const draw = @import("app_draw.zig");
const i18n = @import("i18n");
const tr = i18n.tr;

pub const gap: f64 = 12;
const icon_side: f64 = 20;
const hover_base = 952;

pub fn active(app: *const App) bool {
    return app.search_visible and (app.search.text.items.len != 0 or app.search_filters.hasAny());
}

pub const Progress = enum { complete, pending, more, partial };

pub fn matchCount(buf: []u8, count: usize, progress: Progress) []const u8 {
    var count_bytes: [128]u8 = undefined;
    const matches = i18n.fmt(&count_bytes, i18n.trn("{count} match", "{count} matches", count), .{ .count = count }) catch tr("Matches");
    const detail = switch (progress) {
        .complete => return std.fmt.bufPrint(buf, "{s}", .{matches}) catch tr("Matches"),
        .pending => tr("Searching…"),
        .more => tr("More results available"),
        .partial => tr("Partial results"),
    };
    return std.fmt.bufPrint(buf, "{s} · {s}", .{ matches, detail }) catch
        std.fmt.bufPrint(buf, "{s}", .{matches}) catch tr("Matches");
}

/// One right-aligned count slot. A notice, selection summary or large
/// translated label may elide itself, but the Terminal hit box stays fixed.
pub fn countRect(bar: Rect, terminal_x: f64, measured: f64) Rect {
    const left = bar.x + 14;
    const right = @max(left, terminal_x - gap);
    const width = @min(@max(0, measured), right - left);
    return .{ .x = right - width, .y = bar.y, .w = width, .h = bar.h };
}

pub const Icons = struct {
    x: f64,
    y: f64,
    h: f64,
    kinds: [std.meta.tags(Kind).len]Kind = undefined,
    len: usize = 0,

    pub fn rect(self: Icons, index: usize) Rect {
        return .{ .x = self.x + icon_side * @as(f64, @floatFromInt(index)), .y = self.y, .w = icon_side, .h = self.h };
    }

    fn hit(self: Icons, x: f64, y: f64) ?usize {
        for (0..self.len) |index| {
            if (self.rect(index).contains(x, y)) return index;
        }
        return null;
    }
};

pub const CriteriaGeometry = union(enum) {
    summary: f64,
    icons: Icons,
};

/// Give the already laid out media and count their measured areas first.
/// The criteria text is all-or-nothing; if it cannot fit, show only icons.
pub fn criteriaGeometry(count: Rect, occupied_left: f64, summary_width: f64, kinds: []const Kind) ?CriteriaGeometry {
    if (kinds.len == 0 or kinds.len > std.meta.tags(Kind).len) return null;
    const right = count.x - gap;
    const width = right - occupied_left;
    if (summary_width > 0 and summary_width <= width) return .{ .summary = right - summary_width };
    const icons_width = icon_side * @as(f64, @floatFromInt(kinds.len));
    if (width < icons_width) return null;
    var icons: Icons = .{ .x = right - icons_width, .y = count.y + 3, .h = count.h - 6, .len = kinds.len };
    @memcpy(icons.kinds[0..kinds.len], kinds);
    return .{ .icons = icons };
}

pub fn paintIcons(app: *App, cr: *c.cairo_t, icons: Icons) void {
    app.search_status_icons = icons;
    for (icons.kinds[0..icons.len], 0..) |kind, index| {
        const rect = icons.rect(index);
        const glyph: f64 = 15;
        var layer = cairo.Layer.beginVisible(cr, .{
            .x = @floatCast(rect.x + (rect.w - glyph) / 2),
            .y = @floatCast(rect.y + (rect.h - glyph) / 2),
            .w = glyph,
            .h = glyph,
        }) orelse continue;
        defer layer.finish();
        layer.renderer.drawIcon(0, 0, glyph, glyph, .{
            .id = @import("app_search_filter_ui.zig").iconFor(kind),
            .color = ui.theme.global.window_fg,
        });
    }
}

pub fn hoverKey(app: *const App, x: f64, y: f64) ?usize {
    if (app.chooser != null or app.dialog != null or app.menu != null or !active(app)) return null;
    const icons = app.search_status_icons orelse return null;
    const index = icons.hit(x, y) orelse return null;
    if (!app.search_filters.has(icons.kinds[index])) return null;
    return hover_base + index;
}

fn measure(cr: *c.cairo_t, label: []const u8) f64 {
    return draw.measureText(cr, label, cairo.textSize(), false);
}

pub fn renderTip(app: *App, cr: *c.cairo_t) void {
    const key = hoverKey(app, app.mouse_x, app.mouse_y) orelse return;
    const icons = app.search_status_icons.?;
    const index = key - hover_base;
    const anchor = icons.rect(index);
    var text: [4608]u8 = undefined;
    const label = app.search_filters.tooltip(icons.kinds[index], &text) orelse return;
    const window_width: f64 = @floatFromInt(app.w);
    if (window_width <= 48 or anchor.y <= 40) return;
    const max_width: f32 = @floatCast(window_width - 16);
    const card_width = @min(tooltip.width(@floatCast(measure(cr, label))), max_width);
    var storage: [24][]const u8 = undefined;
    var max_lines: usize = 1;
    while (max_lines < storage.len and tooltip.height(max_lines + 1) + 12 <= anchor.y) max_lines += 1;
    const lines = tooltip.wrap(label, tooltip.textWidth(card_width), storage[0..max_lines], cr, measure);
    if (lines.len == 0) return;
    const card_height = tooltip.height(lines.len);
    const x = std.math.clamp(anchor.x + anchor.w - card_width, 8, window_width - card_width - 8);
    const y = anchor.y - card_height - 8;
    cairo.drawTooltip(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = card_width, .h = card_height }, lines, tooltip.look(ui.theme.global.app_toolbar, ui.theme.global.window_fg, ui.theme.shellPalette().accent, false));
}
