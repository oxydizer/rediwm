// A decoded image handed to the scene graph as a plain data-pointer buffer,
// on the same footing as the chrome that chrome.ChromeBuffer rasterizes.
const wlr = @import("wlroots");

const png = @import("png.zig");
const gpa = @import("main.zig").gpa;

const ImageBuffer = @This();

base: wlr.Buffer,
width: i32,
height: i32,
format: u32,
pixels: []u32,

const drm_format_argb8888: u32 = 0x34325241; // DRM_FORMAT_ARGB8888
pub const drm_format_xrgb8888: u32 = 0x34325258; // DRM_FORMAT_XRGB8888

const impl = wlr.Buffer.Impl{
    .destroy = destroy,
    .get_dmabuf = null,
    .get_shm = null,
    .begin_data_ptr_access = beginDataPtrAccess,
    .end_data_ptr_access = endDataPtrAccess,
};

pub fn createFromPng(bytes: []const u8) !*ImageBuffer {
    const decoded = try png.decode(gpa, bytes);
    errdefer decoded.deinit(gpa);
    return createFromDecoded(decoded);
}

/// Takes ownership of `decoded.pixels`.
pub fn createFromDecoded(decoded: png.Image) !*ImageBuffer {
    const image = try gpa.create(ImageBuffer);
    errdefer gpa.destroy(image);
    image.* = .{
        .base = undefined,
        .width = decoded.width,
        .height = decoded.height,
        .format = if (decoded.has_alpha) drm_format_argb8888 else drm_format_xrgb8888,
        .pixels = decoded.pixels,
    };
    image.base.init(&impl, decoded.width, decoded.height);
    return image;
}

/// Allocate an owned compositor raster, in premultiplied ARGB8888.
pub fn createSolid(width: i32, height: i32, color: u32) !*ImageBuffer {
    const image = try gpa.create(ImageBuffer);
    errdefer gpa.destroy(image);
    const pixels = try gpa.alloc(u32, @as(usize, @intCast(width)) * @as(usize, @intCast(height)));
    @memset(pixels, color);
    image.* = .{ .base = undefined, .width = width, .height = height, .format = drm_format_argb8888, .pixels = pixels };
    image.base.init(&impl, width, height);
    return image;
}

fn destroy(base: *wlr.Buffer) callconv(.c) void {
    base.finish();
    const image: *ImageBuffer = @fieldParentPtr("base", base);
    gpa.free(image.pixels);
    gpa.destroy(image);
}

fn beginDataPtrAccess(
    base: *wlr.Buffer,
    _: u32,
    data: **anyopaque,
    format: *u32,
    stride: *usize,
) callconv(.c) bool {
    const image: *ImageBuffer = @fieldParentPtr("base", base);
    data.* = @ptrCast(image.pixels.ptr);
    format.* = image.format;
    stride.* = @as(usize, @intCast(image.width)) * @sizeOf(u32);
    return true;
}

fn endDataPtrAccess(_: *wlr.Buffer) callconv(.c) void {}
