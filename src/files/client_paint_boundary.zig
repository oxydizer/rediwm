//! Keep the content renderer's Cairo operations inside the window body.
const std = @import("std");
const c = @import("c_gfx");

pub fn beginBody(cr: *c.cairo_t, width: i32, height: i32, titlebar: i32) void {
    c.cairo_translate(cr, 0, @floatFromInt(titlebar));
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(width), @floatFromInt(height));
    c.cairo_clip(cr);
}

test "Files body background paint preserves client header pixels at scale and respects partial damage" {
    for ([_]i32{ 1, 2 }) |scale| {
        const w = 40;
        const titlebar = 8;
        const body = 20;
        const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w * scale, (titlebar + body) * scale) orelse return error.Cairo;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse return error.Cairo;
        defer c.cairo_destroy(cr);
        c.cairo_scale(cr, @floatFromInt(scale), @floatFromInt(scale));

        // A visible accent and close mark in the header; the exact background
        // operation used by App.render must never erase either.
        c.cairo_set_source_rgb(cr, 1, 0, 0);
        c.cairo_paint(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_rectangle(cr, 30, 2, 4, 4);
        c.cairo_fill(cr);

        c.cairo_save(cr);
        beginBody(cr, w, body, titlebar);
        c.cairo_set_source_rgb(cr, 0, 0, 1);
        c.cairo_paint(cr);
        c.cairo_restore(cr);

        c.cairo_surface_flush(surface);
        const data: [*]const u32 = @ptrCast(@alignCast(c.cairo_image_surface_get_data(surface)));
        const stride: usize = @intCast(@divExact(c.cairo_image_surface_get_stride(surface), 4));
        const d: usize = @intCast(scale);
        try std.testing.expectEqual(@as(u32, 0xffff0000), data[2 * d * stride + 2 * d]);
        try std.testing.expectEqual(@as(u32, 0xffffffff), data[3 * d * stride + 31 * d]);
        try std.testing.expectEqual(@as(u32, 0xff0000ff), data[(titlebar + 5) * d * stride + 5 * d]);

        // Intersect the caller's partial damage clip instead of resetting it.
        c.cairo_save(cr);
        c.cairo_rectangle(cr, 1, titlebar + 1, 2, 2);
        c.cairo_clip(cr);
        beginBody(cr, w, body, titlebar);
        c.cairo_set_source_rgb(cr, 0, 1, 0);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
        c.cairo_surface_flush(surface);
        try std.testing.expectEqual(@as(u32, 0xff00ff00), data[(titlebar + 2) * d * stride + 2 * d]);
        try std.testing.expectEqual(@as(u32, 0xff0000ff), data[(titlebar + 5) * d * stride + 5 * d]);
        try std.testing.expectEqual(@as(u32, 0xffffffff), data[3 * d * stride + 31 * d]);
    }
}
