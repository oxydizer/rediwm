//! Shared context-menu appearance for Files, Editor and the desktop.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("cairo.zig");
const theme = @import("theme.zig");
const IconId = @import("layout.zig").IconId;

pub const width = 216;
pub const row_height = 32;
pub const padding = 6;
pub const separator_space = 7;

/// How much of a menu `width` wide a row spends on something other than its
/// label: the menu's padding, the icon column and the right edge.
pub fn labelInset(submenu: bool) i32 {
    return 2 * padding + 36 + @as(i32, if (submenu) 28 else 12);
}
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    pub fn contains(rect: Rect, x: f64, y: f64) bool {
        return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
    }
};

/// One page of a menu that may be too tall to show whole: where each of its
/// rows sits, from the menu's top left corner. It is laid out once, and the
/// paging, the menu's height, drawing and hit testing all read it, so a click
/// lands on what was drawn.
pub const Page = struct {
    pub const capacity = 256;
    pub const Slot = struct {
        top: i32,
        /// A separator line is drawn above this row.
        separator: bool,
    };

    /// The menu's index of the page's first row.
    first: usize = 0,
    len: usize = 0,
    slots: [capacity]Slot = undefined,
    bottom: i32 = padding,

    /// Places the next row, unless the menu would then be taller than
    /// `max_height`; the first row always goes on. A separator at the top of a
    /// page would divide nothing, so the first row never has one.
    pub fn add(page: *Page, separator: bool, max_height: i32) bool {
        const divided = separator and page.len > 0;
        const top = page.bottom + @as(i32, if (divided) separator_space else 0);
        if (page.len == capacity or (page.len > 0 and top + row_height + padding > max_height)) return false;
        page.slots[page.len] = .{ .top = top, .separator = divided };
        page.len += 1;
        page.bottom = top + row_height;
        return true;
    }

    /// The menu's height with these rows.
    pub fn height(page: *const Page) i32 {
        return page.bottom + padding;
    }

    /// The menu's index one past the page's last row.
    pub fn end(page: *const Page) usize {
        return page.first + page.len;
    }

    /// The box of the page's `i`th row in a menu `menu_width` wide.
    pub fn rowBox(page: *const Page, i: usize, menu_width: i32) Rect {
        return .{ .x = padding, .y = @floatFromInt(page.slots[i].top), .w = @floatFromInt(menu_width - 2 * padding), .h = row_height };
    }

    /// The menu's index of the row under a point.
    pub fn rowAt(page: *const Page, x: f64, y: f64, menu_width: i32) ?usize {
        for (0..page.len) |i| if (page.rowBox(i, menu_width).contains(x, y)) return page.first + i;
        return null;
    }
};

fn rounded(cr: *c.cairo_t, rect: Rect, radius: f64) void {
    ui.roundedPath(cr, rect.x, rect.y, rect.w, rect.h, radius);
}

pub fn frame(cr_any: *anyopaque, box: Rect, context: bool) void {
    const cr: *c.cairo_t = @ptrCast(cr_any);
    const radius: f64 = if (context) 12 else 7;
    var shadow = theme.global.shadow;
    shadow[3] *= 0.16;
    for (0..6) |step| {
        const spread: f64 = @floatFromInt(step);
        rounded(cr, .{ .x = box.x - spread, .y = box.y + 3 - spread, .w = box.w + 2 * spread, .h = box.h + 2 * spread }, radius + spread);
        ui.setSource(cr, shadow);
        c.cairo_fill(cr);
    }
    rounded(cr, box, radius);
    ui.setSource(cr, theme.global.app_toolbar);
    c.cairo_fill_preserve(cr);
    ui.setSource(cr, theme.global.app_item_border);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

pub const Row = struct {
    label: []const u8,
    hint: ?[]const u8 = null,
    icon: ?IconId = null,
    submenu: bool = false,
    selected: bool = false,
    separator: bool = false,
    /// Shown faded, without a hover highlight; the owner ignores activation.
    disabled: bool = false,
};

/// The row fill `row` paints when `selected`. `alpha` scales it, so a glide
/// can draw one fill under the labels instead of inside each row.
pub fn highlight(cr_any: *anyopaque, box: Rect, alpha: f32, context: bool) void {
    if (alpha <= 0 or box.w <= 0 or box.h <= 0) return;
    const cr: *c.cairo_t = @ptrCast(cr_any);
    rounded(cr, box, if (context) 7 else 4);
    var color = if (context) theme.global.app_item_hover else theme.global.app_nav_selected;
    color[3] *= alpha;
    ui.setSource(cr, color);
    c.cairo_fill(cr);
}

/// A fill sitting `fraction` of the way from `low` to `high`.
pub fn glideBox(low: Rect, high: Rect, fraction: f32) Rect {
    const t: f64 = fraction;
    return .{
        .x = low.x + (high.x - low.x) * t,
        .y = low.y + (high.y - low.y) * t,
        .w = low.w + (high.w - low.w) * t,
        .h = low.h + (high.h - low.h) * t,
    };
}

pub fn row(cr_any: *anyopaque, box: Rect, opts: Row, context: bool) void {
    const cr: *c.cairo_t = @ptrCast(cr_any);
    // Desktop menus use app surfaces without resolving the compositor's theme forApp.
    const foreground_color = theme.global.app_fg orelse theme.global.window_fg;
    if (opts.separator) {
        ui.setSource(cr, theme.global.app_divider);
        c.cairo_set_line_width(cr, 1);
        c.cairo_move_to(cr, box.x + 6, box.y - 3.5);
        c.cairo_line_to(cr, box.x + box.w - 6, box.y - 3.5);
        c.cairo_stroke(cr);
    }
    var foreground = foreground_color;
    if (opts.disabled) foreground[3] *= 0.4;
    // A caller that glides draws this once, under the rows, and passes selected false.
    if (opts.selected and !opts.disabled) highlight(cr, box, 1, context);
    if (opts.icon) |id| {
        const size: f32 = if (context) 16 else 14;
        if (ui.Layer.begin(cr, .{ .x = @floatCast(box.x + (if (context) @as(f64, 10) else 4)), .y = @floatCast(box.y + (box.h - size) / 2), .w = size, .h = size })) |layer_value| {
            var layer = layer_value;
            layer.renderer.drawIcon(0, 0, size, size, .{ .id = id, .color = foreground });
            layer.finish();
        }
    }
    const metrics = ui.fontMetrics(cr, ui.textSize());
    ui.setSource(cr, foreground);
    const label_x = box.x + (if (context) @as(f64, 36) else 24);
    const label_y = box.y + (box.h + metrics.ascent - metrics.descent) / 2;
    // Where the chevron, the hint or the row's edge starts.
    var label_end = box.x + box.w - @as(f64, if (opts.submenu) 24 else 4);
    if (opts.hint) |hint| label_end = box.x + box.w - 12 - ui.measureText(cr, hint, ui.statusSize(), false);
    // Only a label that would run into it is cut, with an ellipsis.
    if (ui.measureText(cr, opts.label, ui.textSize(), false) <= label_end - label_x) {
        ui.drawText(cr, opts.label, label_x, label_y, ui.textSize(), false);
    } else ui.drawEllipsis(cr, opts.label, label_x, label_y, label_end - label_x - 8, ui.textSize(), false);
    if (opts.submenu) {
        const size = 14;
        if (ui.Layer.begin(cr, .{ .x = @floatCast(box.x + box.w - 24), .y = @floatCast(box.y + (box.h - size) / 2), .w = size, .h = size })) |layer_value| {
            var layer = layer_value;
            var color = foreground;
            color[3] *= 0.6;
            layer.renderer.drawIcon(0, 0, size, size, .{ .id = .chevron_right, .color = color });
            layer.finish();
        }
    }
    if (opts.hint) |hint| {
        const hint_metrics = ui.fontMetrics(cr, ui.statusSize());
        var ink = foreground;
        ink[3] *= 0.4;
        ui.setSource(cr, ink);
        ui.drawText(cr, hint, box.x + box.w - 12 - ui.measureText(cr, hint, ui.statusSize(), false), box.y + (box.h + hint_metrics.ascent - hint_metrics.descent) / 2, ui.statusSize(), false);
    }
}

test "a page's rows are hit where they are placed" {
    var page: Page = .{ .first = 4 };
    // Room for two rows and the gap between them, not for a third.
    const max_height = 2 * padding + 2 * row_height + separator_space;
    try std.testing.expect(page.add(true, max_height));
    try std.testing.expect(page.add(true, max_height));
    try std.testing.expect(!page.add(false, max_height));
    try std.testing.expectEqual(@as(usize, 6), page.end());
    try std.testing.expectEqual(max_height, page.height());
    // The separator that would top the page is dropped.
    try std.testing.expect(!page.slots[0].separator and page.slots[1].separator);
    for (0..page.len) |i| {
        const box = page.rowBox(i, width);
        try std.testing.expectEqual(@as(?usize, 4 + i), page.rowAt(box.x, box.y, width));
        try std.testing.expectEqual(@as(?usize, 4 + i), page.rowAt(box.x + box.w - 1, box.y + box.h - 1, width));
    }
    // The gap above a separated row and the menu's side padding hit nothing.
    try std.testing.expectEqual(@as(?usize, null), page.rowAt(padding, padding + row_height + 3, width));
    try std.testing.expectEqual(@as(?usize, null), page.rowAt(padding - 1, padding, width));
    // A first row taller than the room still goes on.
    var cramped: Page = .{};
    try std.testing.expect(cramped.add(false, 10) and !cramped.add(false, 10));
}
