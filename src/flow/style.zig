//! Shared layout pieces for the editor, flow library and run timeline.
const kit = @import("app_kit");
const ui = kit.ui;
const cairo = ui.cairo;
const c = kit.c;
const form = @import("../utility.zig");
const Panel = form.Panel;
const Part = Panel.Part;
const box = form.box;
const Rect = form.Rect;
const rules = @import("rules.zig");
const Icon = ui.layout.IconId;
const Color = [4]f32;
const Status = @import("history.zig").Status;

pub const top = 54;
pub const footer = 36;
const style = @import("../utility_style.zig");
pub fn heading(panel: *Panel, area: Rect, label: []const u8, color: Color, scale: f32) void {
    var part = style.text(area, label, color, true);
    part.kind.text.font_size = cairo.headingSize() * scale;
    style.put(panel, part);
}

pub fn triggerIcon(trigger: rules.Trigger) Icon {
    return switch (trigger) {
        .manual => .play,
        .application => .grid,
        .headphones => .headphones,
        .screenshot => .region,
        .usb => .usb_stick,
        .sunset => .brightness,
        .shortcut => .keyboard,
        .download => .save,
        .daily => .clock,
    };
}
pub fn actionIcon(kind: rules.Kind) Icon {
    return switch (kind) {
        .launch => .grid,
        .music => .music,
        .volume => .volume,
        .audio_output => .headphones,
        .dnd => .@"suspend",
        .theme => .squares,
        .night_light => .brightness,
        .power_profile => .power_performance,
        .webp => .region,
        .organize => .folder,
        .offer_backup => .drive,
        .notify => .notification,
    };
}
pub fn tone(kind: rules.Kind) Color {
    const theme = ui.theme.global;
    return switch (kind) {
        .volume, .audio_output, .launch => theme.info orelse theme.accent,
        .theme, .dnd, .night_light => theme.accent_2,
        .music, .notify, .power_profile => theme.accent_3,
        else => theme.success orelse theme.app_git_added,
    };
}
pub fn statusColor(status: Status) Color {
    const theme = ui.theme.global;
    return switch (status) {
        .succeeded => theme.success orelse theme.app_git_added,
        .failed => theme.danger,
        .skipped => style.muted(),
    };
}
pub fn statusIcon(status: Status) Icon {
    return switch (status) {
        .succeeded => .checkmark,
        .failed => .close,
        .skipped => .skip_next,
    };
}

pub fn nav(panel: *Panel, area: Rect, id: []const u8, glyph: Icon, label: []const u8, selected: bool, drag: bool) void {
    const color = ui.theme.global.sidebarForeground();
    const cy = area.y + area.h / 2;
    const parts = [_]Part{
        style.icon(area.x + 12, cy, 18, glyph, color),
        style.text(box(area.x + 39, area.y, area.w - (if (drag) @as(f32, 66) else 46), area.h), label, color, selected),
        style.icon(area.x + area.w - 22, cy, 14, .drag_handle, style.fade(color, 0.65)),
    };
    panel.row(area, id, selected, parts[0..if (drag) @as(usize, 3) else 2]);
}

fn fill(cr: *c.cairo_t, area: Rect, color: Color) void {
    cairo.setSource(cr, color);
    c.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
    c.cairo_fill(cr);
}
pub fn paint(panel: *Panel, cr: *c.cairo_t, sidebar: f32, editor: bool) void {
    const theme = ui.theme.global;
    const y: f32 = if (editor) top else 0;
    const bottom = panel.h - footer;
    cairo.setSource(cr, style.fade(theme.window_fg, 0.19));
    var dy = y + 11;
    while (dy < bottom) : (dy += 17) {
        var dx = sidebar + 12;
        while (dx < panel.w) : (dx += 17) c.cairo_rectangle(cr, dx, dy, 1.2, 1.2);
    }
    c.cairo_fill(cr);
    fill(cr, box(0, y, sidebar, bottom - y), theme.app_sidebar);
    fill(cr, box(sidebar, y, 1, bottom - y), theme.app_divider);
    if (editor) {
        fill(cr, box(0, 0, panel.w, top), theme.app_toolbar);
        fill(cr, box(0, top - 1, panel.w, 1), theme.app_divider);
        if (panel.find("append")) |node| {
            const area = form.bounds(node);
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            cairo.roundedPath(cr, area.x, area.y, area.w, area.h, 7);
            cairo.setSource(cr, theme.app_sidebar);
            c.cairo_fill_preserve(cr);
            c.cairo_set_dash(cr, &[_]f64{ 5, 4 }, 2, 0);
            c.cairo_set_line_width(cr, 1);
            cairo.setSource(cr, style.muted());
            c.cairo_stroke(cr);
        }
    }
    fill(cr, box(0, bottom, panel.w, footer), theme.app_toolbar);
    fill(cr, box(0, bottom, panel.w, 1), theme.app_divider);
}
