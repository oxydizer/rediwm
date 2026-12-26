//! Remaining lifetime, not preview presentation. Both notification hosts
//! use the Files ghost-file determinate ring, with its fraction reversed.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const Rect = ui.widgets.field.Rect;

pub const frame_ms: i64 = ui.widgets.progress_ring.frame_ms;

pub const Sample = struct {
    fraction: f64,
    running: bool,
};

pub fn sample(deadline_ms: ?i64, duration_ms: i64, now_ms: i64, paused_at_ms: ?i64) ?Sample {
    const deadline = deadline_ms orelse return null;
    if (duration_ms <= 0) return null;
    const remaining = std.math.clamp(deadline -| (paused_at_ms orelse now_ms), 0, duration_ms);
    if (remaining == 0 and paused_at_ms == null) return null;
    return .{
        .fraction = @as(f64, @floatFromInt(remaining)) / @as(f64, @floatFromInt(duration_ms)),
        .running = paused_at_ms == null and remaining > 0,
    };
}

pub fn enabled() bool {
    return ui.anim.enabled() and !ui.anim.reducedMotion();
}

pub fn due(now_ms: i64, painted_ms: i64) bool {
    return now_ms < painted_ms or now_ms -| painted_ms >= frame_ms;
}

/// Paint only inside the existing button bounds and active clip. No extra
/// widget or hit geometry; use the same stroke/track as Files ghost rows.
pub fn paint(renderer: *ui.paint.Renderer, box: Rect, current: Sample) bool {
    if (!enabled() or box.w <= 6 or box.h <= 6) return false;
    const clip = renderer.effectiveClip();
    if (clip) |bounds| {
        // Files' ring has a radius of half the shorter side minus 3,
        // plus its 1px outer stroke. Do not wake for a clipped empty edge.
        const reach = @min(box.w, box.h) / 2 - 2;
        const cx = box.x + box.w / 2;
        const cy = box.y + box.h / 2;
        if (cx + reach <= bounds.x or cx - reach >= bounds.x + bounds.w or
            cy + reach <= bounds.y or cy - reach >= bounds.y + bounds.h) return false;
    }
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(renderer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, renderer.width, renderer.height, renderer.width * 4) orelse return false;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return false;
    defer c.cairo_destroy(cr);
    if (renderer.textClip(clip)) |bounds| {
        c.cairo_rectangle(cr, @floatFromInt(bounds.x), @floatFromInt(bounds.y), @floatFromInt(bounds.w), @floatFromInt(bounds.h));
        c.cairo_clip(cr);
    }
    c.cairo_scale(cr, renderer.scale, renderer.scale);
    var color = (renderer.palette orelse ui.theme.global).accent;
    if (!current.running) color[3] *= 0.65;
    ui.cairo.drawProgressRing(cr, .{
        .x = box.x,
        .y = box.y,
        .w = box.w,
        .h = box.h,
    }, current.fraction, color);
    c.cairo_surface_flush(surface);
    renderer.clean = false;
    return true;
}

test "notification countdown samples actual finite deadline, pause, reset and expiry" {
    try std.testing.expect(sample(null, 5000, 100, null) == null);
    try std.testing.expect(sample(100, 0, 0, null) == null);
    try std.testing.expectEqual(@as(f64, 1), sample(6000, 5000, 1000, null).?.fraction);
    try std.testing.expectEqual(@as(f64, 0.5), sample(6000, 5000, 3500, null).?.fraction);
    const paused = sample(6000, 5000, 9000, 3500).?;
    try std.testing.expectEqual(@as(f64, 0.5), paused.fraction);
    try std.testing.expect(!paused.running);
    // An actual explicit unhover/lock reset supplies the new deadline.
    try std.testing.expectEqual(@as(f64, 1), sample(14000, 5000, 9000, null).?.fraction);
    try std.testing.expect(sample(6000, 5000, 6000, null) == null);
    try std.testing.expect(!due(31, 0));
    try std.testing.expect(due(32, 0));
}

test "remaining ring uses the shared raster, preserves the close center and respects clipping" {
    const old_enabled = ui.anim.enabled();
    const old_reduced = ui.anim.reducedMotion();
    defer {
        ui.anim.setEnabled(old_enabled);
        ui.anim.setReducedMotion(old_reduced);
    }
    ui.anim.setEnabled(true);
    ui.anim.setReducedMotion(false);
    var full: [96 * 96]u32 = @splat(0);
    var half: [96 * 96]u32 = @splat(0);
    var clipped: [96 * 96]u32 = @splat(0);
    const box: Rect = .{ .x = 8, .y = 8, .w = 44, .h = 44 };
    var a = ui.paint.Renderer.init(&full, 96, 96, 1.5);
    var b = ui.paint.Renderer.init(&half, 96, 96, 1.5);
    var offscreen = ui.paint.Renderer.init(&clipped, 96, 96, 1.5);
    try std.testing.expect(paint(&a, box, .{ .fraction = 1, .running = true }));
    try std.testing.expect(paint(&b, box, .{ .fraction = 0.5, .running = true }));
    try std.testing.expect(!std.mem.eql(u32, &full, &half));
    try std.testing.expectEqual(@as(u32, 0), full[45 * 96 + 45]);
    try std.testing.expectEqual(@as(u32, 0), half[45 * 96 + 45]);
    offscreen.clip = .{ .x = 60, .y = 60, .w = 4, .h = 4 };
    try std.testing.expect(!paint(&offscreen, box, .{ .fraction = 1, .running = true }));
    ui.anim.setReducedMotion(true);
    offscreen.clip = null;
    try std.testing.expect(!paint(&offscreen, box, .{ .fraction = 1, .running = true }));
    for (clipped) |pixel| try std.testing.expectEqual(@as(u32, 0), pixel);
}
