//! Shared resvg adapter for icons, cursor artwork and the splash generator.
//! The caller owns the square, premultiplied ARGB32 raster.
const std = @import("std");

extern fn rediwm_svg_parse(data: [*]const u8, len: usize) ?*Tree;
extern fn rediwm_svg_destroy(tree: *Tree) void;
extern fn rediwm_svg_dimensions(tree: *const Tree, w: *u32, h: *u32) void;
extern fn rediwm_svg_render(tree: *const Tree, pixels: [*]u8, len: usize, width: u32, height: u32) bool;

pub const max_edge = 32768;
pub const max_pixels = 32 * 1024 * 1024;
pub const Size = struct {
    width: u32,
    height: u32,

    pub fn pixelCount(self: Size) ?usize {
        if (self.width == 0 or self.height == 0 or self.width > max_edge or self.height > max_edge) return null;
        const count = @as(u64, self.width) * self.height;
        return if (count <= max_pixels) @intCast(count) else null;
    }
};
extern fn rediwm_svg_center(tree: *const Tree, id: [*:0]const u8, x: *f64, y: *f64) bool;

pub const Tree = opaque {
    pub fn parse(bytes: []const u8) !*Tree {
        if (bytes.len == 0) return error.BadImage;
        return rediwm_svg_parse(bytes.ptr, bytes.len) orelse error.BadImage;
    }

    pub fn deinit(self: *Tree) void {
        rediwm_svg_destroy(self);
    }

    pub fn center(self: *const Tree, id: [*:0]const u8) ?struct { x: f64, y: f64 } {
        var x: f64 = undefined;
        var y: f64 = undefined;
        if (!rediwm_svg_center(self, id, &x, &y)) return null;
        return .{ .x = x, .y = y };
    }

    pub fn render(self: *const Tree, allocator: std.mem.Allocator, side: u32) ![]u32 {
        // All consumers render icons or masks. Bound both allocation and
        // tiny-skia's intermediate layers even on a malformed size request.
        const max_side = 4096;
        if (side == 0 or side > max_side) return error.BadImage;
        return self.renderSize(allocator, .{ .width = side, .height = side });
    }

    pub fn dimensions(self: *const Tree) Size {
        var size: Size = undefined;
        rediwm_svg_dimensions(self, &size.width, &size.height);
        return size;
    }

    pub fn renderSize(self: *const Tree, allocator: std.mem.Allocator, size: Size) ![]u32 {
        const pixels = try allocator.alloc(u32, size.pixelCount() orelse return error.BadImage);
        errdefer allocator.free(pixels);
        @memset(pixels, 0);
        const bytes = std.mem.sliceAsBytes(pixels);
        if (!rediwm_svg_render(self, bytes.ptr, bytes.len, size.width, size.height)) return error.BadImage;
        // resvg emits RGBA bytes, already premultiplied. Cairo and Xcursor
        // use native 0xAARRGGBB words. Preserve the alpha exactly.
        for (pixels) |*pixel| {
            const rgba: [4]u8 = @bitCast(pixel.*);
            pixel.* = std.mem.readInt(u32, &.{ rgba[3], rgba[0], rgba[1], rgba[2] }, .big);
        }
        return pixels;
    }
};

pub fn rasterize(allocator: std.mem.Allocator, bytes: []const u8, side: u32) ![]u32 {
    const tree = try Tree.parse(bytes);
    defer tree.deinit();
    return tree.render(allocator, side);
}

test "SVG keeps aspect ratio, centers the viewport and preserves premultiplied channels" {
    const a = std.testing.allocator;
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 2">
        \\<rect width="2" height="2" fill="red" opacity=".5"/>
        \\<rect x="2" width="2" height="2" fill="blue"/></svg>
    ;
    const pixels = try rasterize(a, source, 8);
    defer a.free(pixels);
    try std.testing.expectEqual(@as(u32, 0), pixels[0]);
    try std.testing.expectEqual(@as(u32, 0x80800000), pixels[3 * 8 + 1]);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), pixels[3 * 8 + 6]);
    try std.testing.expectEqual(@as(u32, 0), pixels[7 * 8]);
    try std.testing.expectError(error.BadImage, rasterize(a, "<svg", 8));
}

test "a local image reference cannot supply pixels to an SVG" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "other.svg", .data =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>
    });
    const path = try tmp.dir.realPathFileAlloc(io, "other.svg", a);
    defer a.free(path);
    const source = try std.fmt.allocPrint(a,
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="8" height="8">
        \\<image xlink:href="{s}" width="8" height="8"/><rect width="2" height="2"/></svg>
    , .{path});
    defer a.free(source);
    const pixels = try rasterize(a, source, 8);
    defer a.free(pixels);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[0]);
    try std.testing.expectEqual(@as(u32, 0), pixels[4 * 8 + 4]);
}

test "UTF-16 SVG renders in either byte order" {
    const a = std.testing.allocator;
    const source = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>" ++
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"><rect width=\"8\" height=\"8\" fill=\"red\"/></svg>";
    inline for (.{ .little, .big }) |endian| {
        var encoded: [2 * (source.len + 1)]u8 = undefined;
        std.mem.writeInt(u16, encoded[0..2], 0xfeff, endian);
        for (source, 0..) |ch, i| {
            std.mem.writeInt(u16, encoded[2 * (i + 1) ..][0..2], ch, endian);
        }
        const pixels = try rasterize(a, &encoded, 8);
        defer a.free(pixels);
        try std.testing.expectEqual(@as(u32, 0xffff0000), pixels[4 * 8 + 4]);
        try std.testing.expectError(error.BadImage, rasterize(a, encoded[0 .. encoded.len - 1], 8));
    }
}
