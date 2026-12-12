//! Minute-resolution analogue dial. The host owns time sampling and scheduling.
const std = @import("std");
const c = @import("c_gfx");
const cairo = @import("../cairo.zig");
const theme = @import("../theme.zig");
const turn = std.math.pi * 2.0;

pub const Time = struct {
    hour: u8,
    minute: u8,
};

// Unit vectors from twelve o'clock, clockwise. No per-frame trigonometry for
// the dial markings or the minute hand, even in a long list of world clocks.
const ticks = blk: {
    var points: [60]cairo.Point = undefined;
    for (&points, 0..) |*point, index| point.* = direction(@as(f64, @floatFromInt(index)) / 60);
    break :blk points;
};

fn direction(turns: f64) cairo.Point {
    return .{ .x = @sin(turns * turn), .y = -@cos(turns * turn) };
}

fn stroke(cr: *c.cairo_t, vector: cairo.Point, start: f64, end: f64) void {
    c.cairo_move_to(cr, vector.x * start, vector.y * start);
    c.cairo_line_to(cr, vector.x * end, vector.y * end);
}

pub fn paint(cr: *c.cairo_t, box: cairo.ItemBox, time: Time) void {
    const radius = @min(box.w, box.h) / 2;
    if (radius <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    c.cairo_translate(cr, box.x + box.w / 2, box.y + box.h / 2);
    c.cairo_scale(cr, radius, radius);
    c.cairo_new_path(cr);
    const background = theme.global.app_bg;
    const surface = theme.global.app_item;
    const ink = theme.global.window_fg;
    const accent = theme.shellPalette().accent;

    // A softly shaded inset with a thin, brighter rim along its upper edge.
    const dial = c.cairo_pattern_create_radial(-0.24, -0.38, 0, 0, 0, 0.98);
    defer c.cairo_pattern_destroy(dial);
    c.cairo_pattern_add_color_stop_rgba(dial, 0, surface[0], surface[1], surface[2], surface[3]);
    c.cairo_pattern_add_color_stop_rgba(dial, 1, background[0], background[1], background[2], background[3]);
    c.cairo_arc(cr, 0, 0, 0.98, 0, turn);
    c.cairo_set_source(cr, dial);
    c.cairo_fill_preserve(cr);
    const rim = c.cairo_pattern_create_linear(-0.3, -1, 0.3, 1);
    defer c.cairo_pattern_destroy(rim);
    c.cairo_pattern_add_color_stop_rgba(rim, 0, ink[0], ink[1], ink[2], ink[3] * 0.36);
    c.cairo_pattern_add_color_stop_rgba(rim, 1, ink[0], ink[1], ink[2], ink[3] * 0.12);
    c.cairo_set_source(cr, rim);
    c.cairo_set_line_width(cr, 0.035);
    c.cairo_stroke(cr);

    if (radius >= 24) {
        for (ticks, 0..) |tick, index| {
            if (index % 5 != 0) stroke(cr, tick, 0.895, 0.94);
        }
        c.cairo_set_source_rgba(cr, ink[0], ink[1], ink[2], ink[3] * 0.34);
        c.cairo_set_line_width(cr, 0.018);
        c.cairo_stroke(cr);
    }
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    for (1..12) |hour| stroke(cr, ticks[hour * 5], 0.84, 0.925);
    c.cairo_set_source_rgba(cr, ink[0], ink[1], ink[2], ink[3] * 0.78);
    c.cairo_set_line_width(cr, 0.039);
    c.cairo_stroke(cr);
    stroke(cr, ticks[0], 0.83, 0.925);
    cairo.setSource(cr, accent);
    c.cairo_set_line_width(cr, 0.058);
    c.cairo_stroke(cr);

    const minutes: f64 = @floatFromInt(time.minute);
    const hours: f64 = @floatFromInt(time.hour % 12);
    cairo.setSource(cr, ink);
    stroke(cr, direction((hours + minutes / 60) / 12), 0, 0.57);
    c.cairo_set_line_width(cr, 0.103);
    c.cairo_stroke(cr);
    stroke(cr, ticks[time.minute], 0, 0.76);
    c.cairo_set_line_width(cr, 0.074);
    c.cairo_stroke(cr);
    c.cairo_arc(cr, 0, 0, 0.078, 0, turn);
    cairo.setSource(cr, accent);
    c.cairo_fill(cr);
}
