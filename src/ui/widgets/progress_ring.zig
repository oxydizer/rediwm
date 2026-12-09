//! The circular loading mark shared by Files and the tab strip.
const std = @import("std");
const c = @import("c_gfx");
const anim = @import("../anim.zig");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;

pub const Progress = packed struct(u16) {
    state: State = .hidden,
    percent: i8 = -1,

    pub const State = enum(u8) { hidden, normal, failed, indeterminate, paused };

    pub fn fromReport(state: u32, percent: i32) ?Progress {
        if (state > @backingInt(State.paused)) return null;
        const mode: State = @fromBackingInt(@intCast(state));
        if (mode == .hidden) return .{};
        return .{
            .state = mode,
            .percent = if (mode == .indeterminate) -1 else @intCast(std.math.clamp(percent, -1, 100)),
        };
    }
};

const turn = 2.0 * std.math.pi;
pub const frame_ms = 32;

pub fn angle(now: i64) f64 {
    return @as(f64, @floatFromInt(@mod(now, 1000))) / 1000.0 * turn;
}

pub fn frame(now: i64) u5 {
    if (!anim.enabled() or anim.reducedMotion()) return 0;
    return @intCast(@mod(@divFloor(now, frame_ms), 32));
}

pub fn paintCairo(cr: *c.cairo_t, cx: f64, cy: f64, radius: f64, density: f64, progress: Progress, rotation: f64) void {
    if (progress.state == .hidden) return;
    const color = if (progress.state == .failed) theme.global.danger else theme.global.file_spinner;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_set_line_width(cr, 1.5 * density);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    if (progress.percent < 0) {
        const start = if (progress.state == .indeterminate) rotation else 0;
        c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3]);
        c.cairo_arc(cr, cx, cy, radius, start, start + 0.75 * turn);
        c.cairo_stroke(cr);
        return;
    }
    c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3] * 0.3);
    c.cairo_arc(cr, cx, cy, radius, 0, turn);
    c.cairo_stroke(cr);
    if (progress.percent == 0) return;
    const start = -std.math.pi / 2.0;
    const fraction = @as(f64, @floatFromInt(progress.percent)) / 100.0;
    c.cairo_set_source_rgba(cr, color[0], color[1], color[2], if (progress.state == .paused) color[3] * 0.65 else color[3]);
    c.cairo_arc(cr, cx, cy, radius, start, start + fraction * turn);
    c.cairo_stroke(cr);
}

/// Reuses the Cairo arc in the shared strip's premultiplied ARGB32 raster.
pub fn paint(renderer: *Renderer, cx: f32, cy: f32, density: f32, progress: Progress, phase: u5) void {
    const radius = 4.5 * density;
    const reach = radius + density + 1 / renderer.scale;
    const clip = renderer.effectiveClip();
    if (clip) |box| {
        if (cx + reach <= box.x or cx - reach >= box.x + box.w or
            cy + reach <= box.y or cy - reach >= box.y + box.h) return;
    }
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(renderer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, renderer.width, renderer.height, renderer.width * 4) orelse return;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return;
    defer c.cairo_destroy(cr);
    if (renderer.textClip(clip)) |box| {
        c.cairo_rectangle(cr, @floatFromInt(box.x), @floatFromInt(box.y), @floatFromInt(box.w), @floatFromInt(box.h));
        c.cairo_clip(cr);
    }
    c.cairo_scale(cr, renderer.scale, renderer.scale);
    paintCairo(cr, cx, cy, radius, density, progress, @as(f64, @floatFromInt(phase)) * (turn / 32.0));
    c.cairo_surface_flush(surface);
    renderer.clean = false;
}
