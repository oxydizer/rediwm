//! Pixel size, PNG size-group selection and SVG/PNG rasterization.
//!
//! The requested side is `round(logical size × output scale / nominal_size)`,
//! matching libhyprcursor 0.1.14. `none` keeps the nearest authored size.
//! `nearest` and `bilinear` resample from the smallest authored size that is
//! at least the request, or the closest smaller one when every size is below
//! it. Hotspots are `round(fraction × side)` in buffer pixels.

const std = @import("std");
const c = @import("c_gfx");
const meta = @import("meta.zig");
const png = @import("../png.zig");
const theme = @import("theme.zig");

pub const max_decoded_side: u32 = 512;

const Handle = opaque {};
const GError = opaque {};
const Rectangle = extern struct { x: f64 = 0, y: f64 = 0, width: f64, height: f64 };
extern fn rsvg_handle_new_from_data([*]const u8, usize, *?*GError) ?*Handle;
extern fn rsvg_handle_render_document(*Handle, *c.cairo_t, *const Rectangle, *?*GError) c_int;
extern fn g_object_unref(*anyopaque) void;
extern fn g_error_free(*GError) void;

pub const Frame = struct {
    side: u32,
    delay_ms: u32,
    /// Buffer pixels, rounded the way libhyprcursor 0.1.14 rounds.
    hotspot_x: i32,
    hotspot_y: i32,
    pixels: []u32,

    pub fn deinit(self: Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

pub fn pixelSide(logical: u32, scale: f32, nominal: f32) u32 {
    const safe_scale: f64 = if (std.math.isFinite(scale) and scale > 0) scale else 1;
    const raw_nominal: f64 = if (std.math.isFinite(nominal)) nominal else 1;
    const safe_nominal = std.math.clamp(raw_nominal, 0.1, 2);
    const px = @round(@as(f64, @floatFromInt(logical)) * safe_scale / safe_nominal);
    if (px < 1) return 1;
    if (px > max_decoded_side) return max_decoded_side;
    return @intFromFloat(px);
}

pub fn hotspotRounded(fraction: f32, side: u32) i32 {
    const value: f64 = if (std.math.isFinite(fraction)) fraction else 0;
    return @intFromFloat(@round(value * @as(f64, @floatFromInt(side))));
}

/// Hotspot passed to `wlr_cursor_set_buffer`: buffer pixels divided by the
/// output scale, in logical coordinates.
pub fn logicalHotspot(buffer_px: i32, scale: f32) i32 {
    const safe: f64 = if (std.math.isFinite(scale) and scale > 0) scale else 1;
    return @intFromFloat(@round(@as(f64, @floatFromInt(buffer_px)) / safe));
}

pub fn selectPngSide(sides: []const u32, target: u32, resize: meta.Resize) ?u32 {
    if (sides.len == 0) return null;
    if (resize == .none) {
        var best: ?u32 = null;
        var best_dist: u32 = 0;
        for (sides) |side| {
            if (side == 0) continue;
            const dist = if (side > target) side - target else target - side;
            if (best == null or dist <= best_dist) {
                best = side;
                best_dist = dist;
            }
        }
        return best;
    }
    for (sides) |side| if (side == target) return target;
    var above: ?u32 = null;
    for (sides) |side| {
        if (side < target) continue;
        if (above == null or side < above.?) above = side;
    }
    if (above) |side| return side;
    var best: ?u32 = null;
    var best_dist: u32 = 0;
    for (sides) |side| {
        if (side == 0 or side > target) continue;
        const dist = target - side;
        if (best == null or dist <= best_dist) {
            best = side;
            best_dist = dist;
        }
    }
    return best;
}

pub fn render(allocator: std.mem.Allocator, shape: theme.Shape, logical: u32, scale: f32) ![]Frame {
    const target = pixelSide(logical, scale, shape.nominal_size);
    var frames: std.ArrayList(Frame) = .empty;
    errdefer {
        for (frames.items) |frame| frame.deinit(allocator);
        frames.deinit(allocator);
    }
    if (shape.kind == .svg) {
        for (shape.images) |image| {
            const pixels = try renderSvg(allocator, image.bytes, target);
            frames.append(allocator, .{
                .side = target,
                .delay_ms = image.delay_ms,
                .hotspot_x = hotspotRounded(shape.hotspot_x, target),
                .hotspot_y = hotspotRounded(shape.hotspot_y, target),
                .pixels = pixels,
            }) catch |err| {
                allocator.free(pixels);
                return err;
            };
        }
        return frames.toOwnedSlice(allocator);
    }

    const sides = try allocator.alloc(u32, shape.images.len);
    defer allocator.free(sides);
    for (shape.images, sides) |image, *side| side.* = image.size;
    const source = selectPngSide(sides, target, shape.resize) orelse return error.NoImage;
    for (shape.images) |image| {
        if (image.size != source) continue;
        const decoded = png.decode(allocator, image.bytes) catch return error.BadImage;
        defer decoded.deinit(allocator);
        if (decoded.width <= 0 or decoded.height <= 0 or decoded.width != decoded.height) return error.BadImage;
        const decoded_side: u32 = @intCast(decoded.width);
        if (decoded_side > max_decoded_side) return error.BadImage;
        const resampled = shape.resize != .none and source != target;
        const side: u32 = if (resampled) target else decoded_side;
        const pixels = if (!resampled)
            try allocator.dupe(u32, decoded.pixels)
        else
            try scaleImage(allocator, decoded.pixels, decoded_side, target, shape.resize == .nearest);
        frames.append(allocator, .{
            .side = side,
            .delay_ms = image.delay_ms,
            .hotspot_x = hotspotRounded(shape.hotspot_x, side),
            .hotspot_y = hotspotRounded(shape.hotspot_y, side),
            .pixels = pixels,
        }) catch |err| {
            allocator.free(pixels);
            return err;
        };
    }
    if (frames.items.len == 0) return error.NoImage;
    return frames.toOwnedSlice(allocator);
}

fn renderSvg(allocator: std.mem.Allocator, svg: []const u8, side: u32) ![]u32 {
    const px: i32 = @intCast(side);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, px, px) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

    var error_value: ?*GError = null;
    const handle = rsvg_handle_new_from_data(svg.ptr, svg.len, &error_value) orelse {
        if (error_value) |gerror| g_error_free(gerror);
        return error.BadImage;
    };
    defer g_object_unref(handle);
    const rect = Rectangle{ .width = @floatFromInt(side), .height = @floatFromInt(side) };
    if (rsvg_handle_render_document(handle, cr, &rect, &error_value) == 0) {
        if (error_value) |gerror| g_error_free(gerror);
        return error.BadImage;
    }
    c.cairo_surface_flush(surface);
    return copySurface(allocator, surface, side);
}

fn scaleImage(allocator: std.mem.Allocator, pixels: []const u32, src_side: u32, dst_side: u32, nearest: bool) ![]u32 {
    const source = try allocator.alloc(u32, pixels.len);
    defer allocator.free(source);
    @memcpy(source, pixels);
    const src_px: i32 = @intCast(src_side);
    const src_surface = c.cairo_image_surface_create_for_data(@ptrCast(source.ptr), c.CAIRO_FORMAT_ARGB32, src_px, src_px, src_px * 4) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(src_surface);
    const dst_px: i32 = @intCast(dst_side);
    const dst_surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, dst_px, dst_px) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(dst_surface);
    const cr = c.cairo_create(dst_surface) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    c.cairo_set_antialias(cr, if (nearest) c.CAIRO_ANTIALIAS_NONE else c.CAIRO_ANTIALIAS_GOOD);
    const pattern = c.cairo_pattern_create_for_surface(src_surface) orelse return error.CairoFailed;
    defer c.cairo_pattern_destroy(pattern);
    c.cairo_pattern_set_extend(pattern, c.CAIRO_EXTEND_NONE);
    c.cairo_pattern_set_filter(pattern, if (nearest) c.CAIRO_FILTER_NEAREST else c.CAIRO_FILTER_GOOD);
    const factor = @as(f64, @floatFromInt(dst_side)) / @as(f64, @floatFromInt(src_side));
    c.cairo_scale(cr, factor, factor);
    c.cairo_set_source(cr, pattern);
    c.cairo_paint(cr);
    c.cairo_surface_flush(dst_surface);
    return copySurface(allocator, dst_surface, dst_side);
}

fn copySurface(allocator: std.mem.Allocator, surface: *c.cairo_surface_t, side: u32) ![]u32 {
    const data = c.cairo_image_surface_get_data(surface) orelse return error.CairoFailed;
    const pixels = try allocator.alloc(u32, @as(usize, side) * side);
    const stride = @as(usize, @intCast(c.cairo_image_surface_get_stride(surface)));
    const bytes: [*]const u8 = @ptrCast(data);
    for (0..side) |y| {
        const row = std.mem.bytesAsSlice(u32, bytes[y * stride ..][0 .. side * 4]);
        @memcpy(pixels[y * side ..][0..side], row);
    }
    return pixels;
}

const rgba_png = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x06, 0x00, 0x00, 0x00, 0x72, 0xb6, 0x0d,
    0x24, 0x00, 0x00, 0x00, 0x14, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
    0x44, 0x60, 0xf0, 0xbf, 0x01, 0xc8, 0xfc, 0x0f, 0x00, 0x2b, 0x69, 0x05, 0x7c, 0x8e, 0xd3, 0x80,
    0xea, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
};

const indexed_png = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x03, 0x00, 0x00, 0x00, 0x45, 0x68, 0xfd,
    0x16, 0x00, 0x00, 0x00, 0x09, 0x50, 0x4c, 0x54, 0x45, 0xff, 0x00, 0x00, 0x00, 0xff, 0x00, 0x00,
    0x00, 0xff, 0x2d, 0x4a, 0xcd, 0x8a, 0x00, 0x00, 0x00, 0x03, 0x74, 0x52, 0x4e, 0x53, 0xff, 0x80,
    0x00, 0x7f, 0x6d, 0x68, 0x78, 0x00, 0x00, 0x00, 0x0e, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63,
    0x60, 0x60, 0x64, 0x60, 0x62, 0x04, 0x00, 0x00, 0x0f, 0x00, 0x05, 0x2b, 0xdc, 0x64, 0x4f, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
};

test "pixel size and hotspot rounding follow the 0.1.14 rules" {
    try std.testing.expectEqual(@as(u32, 48), pixelSide(32, 1.5, 1));
    try std.testing.expectEqual(@as(u32, 32), pixelSide(32, 1.5, 1.5));
    try std.testing.expectEqual(@as(u32, 36), pixelSide(24, 1.5, 1));
    try std.testing.expectEqual(@as(u32, 1), pixelSide(1, 0.1, 2));
    try std.testing.expectEqual(@as(i32, 18), hotspotRounded(0.5, 36));
    try std.testing.expectEqual(@as(i32, 11), hotspotRounded(1.0 / 3.0, 32));
    try std.testing.expectEqual(@as(i32, 12), logicalHotspot(18, 1.5));
}

test "png size groups prefer the next larger source, and none keeps the nearest" {
    const sides = [_]u32{ 16, 32, 32 };
    try std.testing.expectEqual(@as(?u32, 32), selectPngSide(&sides, 24, .bilinear));
    try std.testing.expectEqual(@as(?u32, 32), selectPngSide(&sides, 24, .nearest));
    try std.testing.expectEqual(@as(?u32, 16), selectPngSide(&sides, 20, .none));
    try std.testing.expectEqual(@as(?u32, 32), selectPngSide(&sides, 24, .none));
    try std.testing.expectEqual(@as(?u32, 32), selectPngSide(&sides, 40, .bilinear));
}

test "png and indexed png frames keep pixels, hotspot and delay" {
    const a = std.testing.allocator;
    var id = "left".*;
    var rgba = rgba_png;
    var indexed = indexed_png;
    var images = [_]theme.Image{
        .{ .size = 2, .delay_ms = 25, .bytes = &rgba },
        .{ .size = 2, .delay_ms = 40, .bytes = &indexed },
    };
    const shape = theme.Shape{
        .id = &id,
        .hotspot_x = 0.5,
        .hotspot_y = 0,
        .nominal_size = 1,
        .resize = .nearest,
        .kind = .png,
        .overrides = &.{},
        .images = &images,
    };
    const frames = try render(a, shape, 2, 1);
    defer {
        for (frames) |frame| frame.deinit(a);
        a.free(frames);
    }
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqual(@as(u32, 2), frames[0].side);
    try std.testing.expectEqual(@as(u32, 25), frames[0].delay_ms);
    try std.testing.expectEqual(@as(i32, 1), frames[0].hotspot_x);
    try std.testing.expectEqual(@as(u32, 0xffff0000), frames[0].pixels[0]);
    try std.testing.expectEqual(@as(u32, 0), frames[0].pixels[1]);
    const blue_a = (255 * 128 + 127) / 255;
    try std.testing.expectEqual(@as(u32, 0x80000000) | blue_a, frames[0].pixels[2]);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), frames[0].pixels[3]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), frames[1].pixels[0]);
    const green_a = (255 * 128 + 127) / 255;
    try std.testing.expectEqual(@as(u32, 0x80000000) | (@as(u32, green_a) << 8), frames[1].pixels[1]);
    try std.testing.expectEqual(@as(u32, 0), frames[1].pixels[2]);
    try std.testing.expectEqual(@as(u32, 40), frames[1].delay_ms);
}

test "svg renders the requested square and nearest resample keeps a solid corner" {
    const a = std.testing.allocator;
    var id = "wait".*;
    var svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\" fill=\"red\"/></svg>".*;
    var images = [_]theme.Image{
        .{ .size = 0, .delay_ms = 0, .bytes = &svg },
    };
    const shape = theme.Shape{
        .id = &id,
        .hotspot_x = 0,
        .hotspot_y = 1,
        .nominal_size = 1,
        .resize = .nearest,
        .kind = .svg,
        .overrides = &.{},
        .images = &images,
    };
    const frames = try render(a, shape, 8, 1);
    defer {
        for (frames) |frame| frame.deinit(a);
        a.free(frames);
    }
    try std.testing.expectEqual(@as(u32, 8), frames[0].side);
    try std.testing.expectEqual(@as(i32, 8), frames[0].hotspot_y);
    const pixel = frames[0].pixels[0];
    try std.testing.expect((pixel >> 16) & 0xff > 200);
    try std.testing.expect((pixel >> 24) == 0xff);

    var grown_id = "dot".*;
    var grown_png = rgba_png;
    var grown_images = [_]theme.Image{
        .{ .size = 2, .delay_ms = 0, .bytes = &grown_png },
    };
    const grown = theme.Shape{
        .id = &grown_id,
        .hotspot_x = 0,
        .hotspot_y = 0,
        .nominal_size = 1,
        .resize = .nearest,
        .kind = .png,
        .overrides = &.{},
        .images = &grown_images,
    };
    const scaled = try render(a, grown, 4, 1);
    defer {
        for (scaled) |frame| frame.deinit(a);
        a.free(scaled);
    }
    try std.testing.expectEqual(@as(u32, 4), scaled[0].side);
    try std.testing.expectEqual(@as(u32, 0xffff0000), scaled[0].pixels[0]);
}
