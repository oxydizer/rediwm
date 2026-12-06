//! The look of a list row's hover and selection. `paint` serves compositor
//! panels (widget trees reach it through `paint_widgets.paintRow`); the `draw*`
//! functions serve Cairo apps. All of them are stateless: the host says what
//! state a row is in.
const c = @import("c_gfx");
const theme = @import("../theme.zig");
const paint_mod = @import("../paint.zig");
const cairo = @import("../cairo.zig");
const highlight = @import("highlight.zig");

const setSource = cairo.setSource;
const roundedPath = cairo.roundedPath;
const ItemBox = cairo.ItemBox;
const Rect = cairo.Rect;

pub const State = struct { hover: bool = false, selected: bool = false, focused: bool = false, marker: bool = true };

/// A shell list row. Selected is a filled, outlined card with its marker; hover
/// a quieter fill; keyboard focus takes the focus border over either. Nothing is
/// painted at rest. `head` is the height the marker centres in, for a selected
/// row that is open and taller than its title.
pub fn paint(renderer: *paint_mod.Renderer, box: paint_mod.ClipRect, state: State, head: f32) void {
    if (!state.selected and !state.hover and !state.focused) return;
    const palette = renderer.palette orelse theme.global;
    const resting_border = if (state.selected) palette.start_menu_selected_border else palette.border_soft;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{
        .color = if (state.selected) palette.start_menu_selected_bg else palette.surface_hover,
        .radius = palette.radius,
        .border_width = 1,
        .border_color = if (state.focused) palette.border_focus else resting_border,
        .relief = if (state.selected) palette.row_selected_relief else palette.row_hover_relief,
    });
    if (state.selected and state.marker) paintMarker(renderer, .{ .x = box.x, .y = box.y, .w = box.w, .h = head }, palette.start_menu_selected_marker);
}

/// The accent bar on a selected row's leading edge.
pub fn paintMarker(renderer: *paint_mod.Renderer, box: paint_mod.ClipRect, color: [4]f32) void {
    const marker_h = @max(10, box.h - 18);
    renderer.fillRect(box.x + 3, box.y + (box.h - marker_h) / 2, 3, marker_h, .{
        .color = color,
        .radius = 1.5,
    });
}

/// File and process rows share the same rounded hover/selection card.
pub fn drawItem(cr_any: *anyopaque, box: ItemBox, selected: bool, fill_alpha: f32, border_alpha: f32) void {
    if (box.w <= 0 or box.h <= 0 or (fill_alpha <= 0 and border_alpha <= 0)) return;
    const cr: *c.cairo_t = @ptrCast(cr_any);
    highlight.path(cr, box.x, box.y, box.w, box.h, 6);
    if (fill_alpha > 0) {
        var fill = if (selected) theme.global.app_item_selected else theme.global.app_item_hover;
        fill[3] *= fill_alpha;
        setSource(cr, fill);
        c.cairo_fill_preserve(cr);
    }
    var border = if (selected) theme.shellPalette().accent else theme.global.app_item_border;
    border[3] *= border_alpha;
    setSource(cr, border);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

/// Sidebar hover: the theme's highlight outline filled at `alpha`.
pub fn drawSidebarHover(cr_any: *anyopaque, box: Rect, alpha: f32) void {
    if (box.w <= 0 or box.h <= 0 or alpha <= 0) return;
    const cr: *c.cairo_t = @ptrCast(cr_any);
    sidebarRowPath(cr, box);
    var fill = theme.global.sidebarHover();
    fill[3] *= alpha;
    setSource(cr, fill);
    c.cairo_fill(cr);
}

/// The selected sidebar row: its fill and an accent bar, or with
/// `app_sidebar_selected_marker` an illuminated leading edge. Everything stays
/// inside the row, so the row's own damage covers it.
pub fn drawSidebarSelected(cr_any: *anyopaque, box: Rect) void {
    if (box.w <= 0 or box.h <= 0) return;
    const cr: *c.cairo_t = @ptrCast(cr_any);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const x: f64 = box.x;
    const y: f64 = box.y;
    const w: f64 = box.w;
    const h: f64 = box.h;
    sidebarRowPath(cr, box);
    setSource(cr, theme.global.sidebarSelected());
    c.cairo_fill_preserve(cr);
    c.cairo_clip(cr);
    const accent = theme.shellPalette().accent;
    const marker = theme.global.app_sidebar_selected_marker orelse {
        c.cairo_new_path(cr);
        const bar_h = @min(24, h);
        roundedPath(cr, x, y + (h - bar_h) / 2, 3, bar_h, 1.5);
        setSource(cr, accent);
        c.cairo_fill(cr);
        return;
    };
    const glow = c.cairo_pattern_create_linear(x, 0, x + @min(w, 28), 0) orelse return;
    defer c.cairo_pattern_destroy(glow);
    c.cairo_pattern_add_color_stop_rgba(glow, 0, accent[0], accent[1], accent[2], accent[3] * 0.85);
    c.cairo_pattern_add_color_stop_rgba(glow, 0.25, accent[0], accent[1], accent[2], accent[3] * 0.40);
    c.cairo_pattern_add_color_stop_rgba(glow, 1, accent[0], accent[1], accent[2], 0);
    c.cairo_set_source(cr, glow);
    c.cairo_paint(cr);
    c.cairo_set_source_rgba(cr, marker[0], marker[1], marker[2], marker[3]);
    c.cairo_set_line_width(cr, 3);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_move_to(cr, x + 2.5, y + 5);
    c.cairo_line_to(cr, x + 2.5, y + h - 5);
    c.cairo_stroke(cr);
}

fn sidebarRowPath(cr: *c.cairo_t, box: Rect) void {
    const radius = @min(theme.global.app_sidebar_item_radius, @min(box.w, box.h) / 2);
    highlight.path(cr, box.x, box.y, box.w, box.h, radius);
}
