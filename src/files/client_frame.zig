//! Separate the Files content paint from its client-side frame.
const std = @import("std");
const c = @import("c_gfx");

/// The caller restores the saved state after painting content and its tooltips.
pub fn beginContent(cr: *c.cairo_t, width: i32, height: i32, titlebar_height: i32) void {
    c.cairo_save(cr);
    c.cairo_translate(cr, 0, @floatFromInt(titlebar_height));
    // Translation alone does not restrict cairo_paint to the content.
    // Intersect the app bounds with the existing (possibly partial) clip.
    if (titlebar_height > 0) {
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(width), @floatFromInt(height));
        c.cairo_clip(cr);
    }
}

test "content background paint preserves client-side titlebar and retained damage" {
    for ([_]i32{ 1, 2 }) |scale| {
        const w = 64;
        const h = 36;
        const tbh = 24;
        const image = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w * scale, (h + tbh) * scale) orelse return error.CairoFailed;
        defer c.cairo_surface_destroy(image);
        const cr = c.cairo_create(image) orelse return error.CairoFailed;
        defer c.cairo_destroy(cr);
        c.cairo_scale(cr, @floatFromInt(scale), @floatFromInt(scale));
        c.cairo_set_source_rgb(cr, 0, 1, 0);
        c.cairo_paint(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        // A painted close control in the titlebar.
        c.cairo_rectangle(cr, w - 12, 7, 6, 6);
        c.cairo_fill(cr);
        beginContent(cr, w, h, tbh);
        // Files App.render() uses cairo_paint to fill its background.
        c.cairo_set_source_rgb(cr, 0, 0, 1);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
        try std.testing.expectEqual(@as(u32, 0xff00ff00), pixel(image, 2 * scale, 2 * scale));
        try std.testing.expectEqual(@as(u32, 0xffffffff), pixel(image, (w - 10) * scale, 9 * scale));
        try std.testing.expectEqual(@as(u32, 0xff0000ff), pixel(image, 2 * scale, (tbh + 2) * scale));

        c.cairo_save(cr);
        c.cairo_rectangle(cr, 4, tbh + 4, 6, 6);
        c.cairo_clip(cr);
        beginContent(cr, w, h, tbh);
        c.cairo_set_source_rgb(cr, 1, 0, 0);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
        c.cairo_restore(cr);
        try std.testing.expectEqual(@as(u32, 0xffff0000), pixel(image, 5 * scale, (tbh + 5) * scale));
        try std.testing.expectEqual(@as(u32, 0xff0000ff), pixel(image, 2 * scale, (tbh + 2) * scale));
        try std.testing.expectEqual(@as(u32, 0xffffffff), pixel(image, (w - 10) * scale, 9 * scale));

        // No CSD: the application retains the entire surface, as before.
        beginContent(cr, w, h + tbh, 0);
        c.cairo_set_source_rgb(cr, 1, 0, 1);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
        try std.testing.expectEqual(@as(u32, 0xffff00ff), pixel(image, 2 * scale, 2 * scale));
    }
}

fn pixel(surface: *c.cairo_surface_t, x: i32, y: i32) u32 {
    c.cairo_surface_flush(surface);
    const data = c.cairo_image_surface_get_data(surface);
    const stride = c.cairo_image_surface_get_stride(surface);
    const offset: usize = @intCast(y * stride + x * 4);
    return std.mem.readInt(u32, data[offset..][0..4], @import("builtin").cpu.arch.endian());
}
