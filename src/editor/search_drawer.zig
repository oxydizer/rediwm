//! The always-visible Find drawer grip. Layout and pointer hits share the
//! rail's region; the droplet is only a visual cue.
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const layout = @import("layout.zig");
const App = @import("app.zig").App;

fn area(rect: layout.Rect) ui.Rect {
    return .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) };
}

// The shoulders meet the stripe; the lower edge is softly rounded.
fn dropPath(cr: *c.cairo_t, box: layout.Rect) void {
    const left = box.x;
    const right = box.x + box.w;
    const top = box.y;
    const bottom = box.y + box.h;
    const shoulder = box.w * 0.25;
    c.cairo_new_sub_path(cr);
    c.cairo_move_to(cr, left, top);
    c.cairo_curve_to(cr, left + shoulder * 0.75, top, left + shoulder * 0.5, bottom, left + shoulder * 1.5, bottom);
    c.cairo_line_to(cr, right - shoulder * 1.5, bottom);
    c.cairo_curve_to(cr, right - shoulder * 0.5, bottom, right - shoulder * 0.75, top, right, top);
    c.cairo_close_path(cr);
}

pub fn paint(self: *App, cr: *c.cairo_t, resolved: layout.Layout) void {
    const rail = resolved.search_rail;
    const drop = resolved.search_drop;
    if (rail.w <= 0 or rail.h <= 0 or drop.h <= 0) return;
    var palette = theme.shellPalette();
    // Respect the theme glow strength and reach, but use the shell accent.
    palette.border_glow[0..3].* = palette.accent[0..3].*;
    const pointer: ?ui.Point = if (!self.menu_open and self.close_tab == null and self.px >= 0 and self.py >= 0)
        .{ .x = self.px, .y = self.py }
    else
        null;

    const fill = @import("app.zig").fill;
    fill(cr, rail.x, rail.y, rail.w, rail.h, palette.app_divider);
    ui.drawProximityGlowWithPalette(cr, area(rail), 0, pointer, null, palette);

    c.cairo_save(cr);
    dropPath(cr, drop);
    c.cairo_clip(cr);
    fill(cr, drop.x, drop.y, drop.w, drop.h, palette.app_toolbar);
    ui.drawProximityGlowWithPalette(cr, area(drop), @floatCast(@min(drop.w, drop.h) / 2), pointer, null, palette);
    c.cairo_restore(cr);

    const size = @min(12, drop.h, drop.w);
    const icon: ui.Rect = .{
        .x = @floatCast(drop.x + (drop.w - size) / 2),
        .y = @floatCast(drop.y + (drop.h - size) / 2),
        .w = @floatCast(size),
        .h = @floatCast(size),
    };
    var layer = ui.Layer.begin(cr, icon) orelse return;
    const focused = self.find_open and self.search_focus == .drawer;
    const hover = pointer != null and resolved.search_handle.contains(self.px, self.py);
    layer.renderer.drawIcon(0, 0, icon.w, icon.h, .{
        .id = if (self.find_open) .chevron_up else .search,
        .color = if (focused or hover) palette.accent else palette.app_fg orelse palette.window_fg,
    });
    layer.finish();
}
