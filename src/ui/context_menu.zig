//! Shared context-menu appearance for Files, Editor and the desktop.
const c = @import("c_gfx");
const ui = @import("cairo.zig");
const theme = @import("theme.zig");
const IconId = @import("layout.zig").IconId;

pub const width = 216;
pub const row_height = 32;
pub const padding = 6;
pub const separator_space = 7;

/// Walks a menu's rows from the top: where each starts, counting the padding
/// and the gap above a row that opens a new group.
pub const Stack = struct {
    bottom: i32 = padding,

    pub fn push(stack: *Stack, separator: bool) i32 {
        if (separator) stack.bottom += separator_space;
        const top = stack.bottom;
        stack.bottom += row_height;
        return top;
    }

    /// The menu's height once every row is pushed.
    pub fn height(stack: Stack) i32 {
        return stack.bottom + padding;
    }
};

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
    if (opts.selected and !opts.disabled) {
        rounded(cr, box, if (context) 7 else 4);
        ui.setSource(cr, if (context) theme.global.app_item_hover else theme.global.app_nav_selected);
        c.cairo_fill(cr);
    }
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
