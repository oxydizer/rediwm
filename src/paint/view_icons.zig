const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const ui = kit.ui;
const Button = @import("view_layout.zig").Button;
const Rect = @import("view_layout.zig").Rect;
const Color = [4]f32;

pub fn paint(cr: *c.cairo_t, r: Rect, which: Button, fg: Color) void {
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, r.x + r.w / 2, r.y + r.h / 2);
    const scale = @min(1, @min(r.w, r.h) / 27);
    c.cairo_scale(cr, scale, scale);
    ui.cairo.setSource(cr, fg);
    c.cairo_set_line_width(cr, 2);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    switch (which) {
        .file_menu => {
            c.cairo_move_to(cr, 9, 0);
            c.cairo_curve_to(cr, 9, -7, 3, -10, -2, -9);
            c.cairo_curve_to(cr, -9, -8, -11, -2, -8, 4);
            c.cairo_curve_to(cr, -6, 8, 0, 10, 3, 7);
            c.cairo_curve_to(cr, 5, 5, 1, 3, 4, 1);
            c.cairo_curve_to(cr, 6, -1, 8, 2, 9, 0);
            c.cairo_close_path(cr);
            c.cairo_stroke(cr);
            for ([_][2]f64{ .{ -5, -2 }, .{ -1, -5 }, .{ 4, -5 } }) |dot| {
                c.cairo_new_sub_path(cr);
                c.cairo_arc(cr, dot[0], dot[1], 1.15, 0, 2 * std.math.pi);
            }
            c.cairo_fill(cr);
            return;
        },
        .undo, .redo => {
            if (which == .redo) c.cairo_scale(cr, -1, 1);
            c.cairo_move_to(cr, -3, -7);
            c.cairo_line_to(cr, -8, -2);
            c.cairo_line_to(cr, -3, 3);
            c.cairo_move_to(cr, -8, -2);
            c.cairo_line_to(cr, 1, -2);
            c.cairo_curve_to(cr, 10, -2, 10, 8, 2, 8);
        },
        .pencil => {
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, -6, 2);
            c.cairo_line_to(cr, 5, -9);
            c.cairo_line_to(cr, 9, -5);
            c.cairo_line_to(cr, -2, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, 3, -7);
            c.cairo_line_to(cr, 7, -3);
        },
        .eraser => {
            c.cairo_move_to(cr, -9, 2);
            c.cairo_line_to(cr, 2, -9);
            c.cairo_line_to(cr, 9, -2);
            c.cairo_line_to(cr, 1, 6);
            c.cairo_line_to(cr, -5, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, -4, -3);
            c.cairo_line_to(cr, 3, 4);
        },
        .picker => {
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, -5, 3);
            c.cairo_line_to(cr, 3, -5);
            c.cairo_line_to(cr, 6, -2);
            c.cairo_line_to(cr, -2, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, 1, -7);
            c.cairo_line_to(cr, 8, 0);
            c.cairo_move_to(cr, 4, -7);
            c.cairo_line_to(cr, 7, -10);
            c.cairo_line_to(cr, 11, -6);
            c.cairo_line_to(cr, 8, -3);
        },
        .select => {
            c.cairo_rectangle(cr, -8, -7, 16, 14);
            const dashes = [_]f64{ 2, 2 };
            c.cairo_set_dash(cr, &dashes, dashes.len, 0);
        },
        .pan => {
            for ([_]f64{ -7, -3, 1, 5 }, 0..) |x, i| {
                const tip: f64 = if (i == 1 or i == 2) -9 else -6;
                c.cairo_move_to(cr, x, 3);
                c.cairo_line_to(cr, x, tip);
            }
            c.cairo_move_to(cr, -7, 0);
            c.cairo_line_to(cr, -10, -2);
            c.cairo_line_to(cr, -7, 6);
            c.cairo_curve_to(cr, -3, 10, 5, 10, 8, 2);
            c.cairo_line_to(cr, 8, -3);
            c.cairo_line_to(cr, 5, -3);
        },
        .brush => {
            c.cairo_move_to(cr, -10, 9);
            c.cairo_curve_to(cr, -8, 1, -4, -4, 0, 1);
            c.cairo_curve_to(cr, 4, 6, -3, 9, -10, 9);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, -2, -1);
            c.cairo_line_to(cr, 7, -10);
            c.cairo_line_to(cr, 10, -7);
            c.cairo_line_to(cr, 1, 2);
        },
        .calligraphy => {
            c.cairo_move_to(cr, -9, 9);
            c.cairo_line_to(cr, -4, -4);
            c.cairo_line_to(cr, 3, -9);
            c.cairo_line_to(cr, 9, -3);
            c.cairo_line_to(cr, 4, 4);
            c.cairo_line_to(cr, -9, 9);
            c.cairo_move_to(cr, -9, 9);
            c.cairo_line_to(cr, 1, -1);
            c.cairo_new_sub_path(cr);
            c.cairo_arc(cr, 2, -2, 1.5, 0, 2 * std.math.pi);
        },
        .airbrush => {
            c.cairo_rectangle(cr, -6, -5, 12, 14);
            c.cairo_move_to(cr, -4, -5);
            c.cairo_line_to(cr, -4, -9);
            c.cairo_line_to(cr, 2, -9);
            c.cairo_line_to(cr, 2, -5);
            c.cairo_stroke(cr);
            for ([_][2]f64{ .{ 5, -9 }, .{ 9, -7 }, .{ 10, -11 } }) |dot| {
                c.cairo_new_sub_path(cr);
                c.cairo_arc(cr, dot[0], dot[1], 0.9, 0, 2 * std.math.pi);
            }
            c.cairo_fill(cr);
            return;
        },
        .fill => {
            c.cairo_move_to(cr, -9, -1);
            c.cairo_line_to(cr, -1, -9);
            c.cairo_line_to(cr, 8, 0);
            c.cairo_line_to(cr, -1, 9);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, -7, 1);
            c.cairo_line_to(cr, 7, 1);
            c.cairo_move_to(cr, 9, 3);
            c.cairo_curve_to(cr, 5, 9, 12, 10, 12, 6);
            c.cairo_close_path(cr);
        },
        .text => {
            c.cairo_move_to(cr, -8, -8);
            c.cairo_line_to(cr, 8, -8);
            c.cairo_move_to(cr, 0, -8);
            c.cairo_line_to(cr, 0, 8);
            c.cairo_move_to(cr, -4, 8);
            c.cairo_line_to(cr, 4, 8);
        },
        .line, .arrow => {
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, 8, -8);
            if (which == .arrow) {
                c.cairo_move_to(cr, 0, -8);
                c.cairo_line_to(cr, 8, -8);
                c.cairo_line_to(cr, 8, 0);
            }
        },
        .rect => c.cairo_rectangle(cr, -8, -6, 16, 12),
        .rounded_rect => ui.cairo.roundedPath(cr, -8, -6, 16, 12, 3),
        .ellipse => {
            c.cairo_save(cr);
            c.cairo_scale(cr, 1, 0.75);
            c.cairo_arc(cr, 0, 0, 8, 0, 2 * std.math.pi);
            c.cairo_restore(cr);
        },
        .polygon => {
            for (0..6) |i| {
                const angle = @as(f64, @floatFromInt(i)) * std.math.pi / 3;
                if (i == 0) c.cairo_move_to(cr, @cos(angle) * 9, @sin(angle) * 9) else c.cairo_line_to(cr, @cos(angle) * 9, @sin(angle) * 9);
            }
            c.cairo_close_path(cr);
        },
        .zoom, .commands => {
            c.cairo_arc(cr, -2, -2, 6, 0, 2 * std.math.pi);
            c.cairo_move_to(cr, 3, 3);
            c.cairo_line_to(cr, 9, 9);
            if (which == .zoom) {
                c.cairo_move_to(cr, -5, -2);
                c.cairo_line_to(cr, 1, -2);
                c.cairo_move_to(cr, -2, -5);
                c.cairo_line_to(cr, -2, 1);
            }
        },
        .add_layer => {
            c.cairo_move_to(cr, -7, 0);
            c.cairo_line_to(cr, 7, 0);
            c.cairo_move_to(cr, 0, -7);
            c.cairo_line_to(cr, 0, 7);
        },
        .duplicate_layer => {
            c.cairo_rectangle(cr, -8, -8, 12, 12);
            c.cairo_move_to(cr, 7, -4);
            c.cairo_line_to(cr, 7, 7);
            c.cairo_line_to(cr, -4, 7);
        },
        .delete_layer => {
            c.cairo_move_to(cr, -7, -5);
            c.cairo_line_to(cr, 7, -5);
            c.cairo_rectangle(cr, -5, -3, 10, 11);
            c.cairo_move_to(cr, -2, -8);
            c.cairo_line_to(cr, 2, -8);
        },
        .move_layer_up, .move_layer_down => {
            if (which == .move_layer_down) c.cairo_scale(cr, 1, -1);
            c.cairo_move_to(cr, 0, 8);
            c.cairo_line_to(cr, 0, -8);
            c.cairo_move_to(cr, -6, -2);
            c.cairo_line_to(cr, 0, -8);
            c.cairo_line_to(cr, 6, -2);
        },
        .merge_layer_down => {
            c.cairo_move_to(cr, -6, -8);
            c.cairo_line_to(cr, 0, -2);
            c.cairo_line_to(cr, 6, -8);
            c.cairo_move_to(cr, -6, -1);
            c.cairo_line_to(cr, 0, 5);
            c.cairo_line_to(cr, 6, -1);
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, 8, 8);
        },
        .clear_layer => {
            c.cairo_rectangle(cr, -8, -7, 16, 14);
            c.cairo_move_to(cr, -5, -4);
            c.cairo_line_to(cr, 5, 4);
            c.cairo_move_to(cr, 5, -4);
            c.cairo_line_to(cr, -5, 4);
        },
        .layer_visible => {
            c.cairo_move_to(cr, -9, 0);
            c.cairo_curve_to(cr, -4, -8, 4, -8, 9, 0);
            c.cairo_curve_to(cr, 4, 8, -4, 8, -9, 0);
            c.cairo_close_path(cr);
            c.cairo_new_sub_path(cr);
            c.cairo_arc(cr, 0, 0, 2.8, 0, 2 * std.math.pi);
        },
        .layer_locked => {
            c.cairo_rectangle(cr, -6, -1, 12, 9);
            c.cairo_new_sub_path(cr);
            c.cairo_arc(cr, 0, -1, 4, std.math.pi, 2 * std.math.pi);
        },
        .swap_colors => {
            c.cairo_move_to(cr, -7, -4);
            c.cairo_line_to(cr, 7, -4);
            c.cairo_line_to(cr, 3, -8);
            c.cairo_move_to(cr, 7, 4);
            c.cairo_line_to(cr, -7, 4);
            c.cairo_line_to(cr, -3, 8);
        },
        else => unreachable,
    }
    c.cairo_stroke(cr);
}
