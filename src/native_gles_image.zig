// EGL device selection and DMA-BUF images for the native GLES renderer.
const std = @import("std");
const c = @import("native_scene");
const Graphics = @import("native_gles.zig").Graphics;
const alloc = std.heap.c_allocator;
const Formats = c.struct_dma_formats;
const Texture = c.struct_texture;

pub const Image = struct {
    name: c.GLuint,
    width: c_int,
    height: c_int,
    // A descriptor of a writable target. Its fence is published there.
    fd: c_int,

    pub fn from(image: ?*c.struct_gpu_image) *Image {
        return @ptrCast(@alignCast(image.?));
    }
};

pub fn load(comptime T: type, name: [*:0]const u8) T {
    return @ptrCast(c.eglGetProcAddress(name));
}

fn deviceNumber(path: [*:0]const u8) ?c.dev_t {
    var info: c.struct_stat = undefined;
    if (c.stat(path, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFCHR) return null;
    return info.st_rdev;
}

fn renderNode(device: c.EGLDeviceEXT) ?[*:0]const u8 {
    const query = load(c.PFNEGLQUERYDEVICESTRINGEXTPROC, "eglQueryDeviceStringEXT") orelse return null;
    const path: [*:0]const u8 = query(device, c.EGL_DRM_RENDER_NODE_FILE_EXT) orelse return null;
    return if (deviceNumber(path) != null) path else null;
}

// Choose the device before creating a context. Offloading a surfaceless
// display can otherwise leave EGL reporting a different device for feedback.
pub fn openDisplay(requested: ?[*:0]const u8) c.EGLDisplay {
    const node = requested orelse "";
    // Never connect to an ambient X11 or Wayland display.
    if (node[0] == 0) return c.eglGetPlatformDisplay(c.EGL_PLATFORM_SURFACELESS_MESA, null, null);
    const enumerate = load(c.PFNEGLQUERYDEVICESEXTPROC, "eglQueryDevicesEXT") orelse return null;
    const wanted = deviceNumber(node) orelse return null;
    var count: c.EGLint = 0;
    if (enumerate(0, null, &count) == 0 or count <= 0) return null;
    const devices = alloc.alloc(c.EGLDeviceEXT, @intCast(count)) catch return null;
    defer alloc.free(devices);
    if (enumerate(count, devices.ptr, &count) == 0) return null;
    for (devices[0..@intCast(count)]) |device| {
        const candidate = renderNode(device) orelse continue;
        if (deviceNumber(candidate) == wanted) return c.eglGetPlatformDisplay(c.EGL_PLATFORM_DEVICE_EXT, device, null);
    }
    return null;
}

// Offer every modifier that a regular 2D texture can sample.
fn collect(display: c.EGLDisplay, formats: ?*Formats, query: anytype, format: u32) bool {
    var count: c.EGLint = 0;
    if (query(display, @intCast(format), 0, null, null, &count) == 0 or count <= 0) return true;
    const modifiers = alloc.alloc(c.EGLuint64KHR, @intCast(count)) catch return false;
    defer alloc.free(modifiers);
    const external = alloc.alloc(c.EGLBoolean, @intCast(count)) catch return false;
    defer alloc.free(external);
    if (query(display, @intCast(format), count, modifiers.ptr, external.ptr, &count) == 0) return false;
    const found: usize = @intCast(@max(count, 0));
    for (modifiers[0..found], external[0..found]) |modifier, special| {
        if (special == 0 and !c.dma_offer(formats, format, modifier)) return false;
    }
    return true;
}

fn has(extensions: [*:0]const u8, name: []const u8) bool {
    return std.mem.find(u8, std.mem.span(extensions), name) != null;
}

export fn gpu_enumerate(opaque_graphics: ?*c.struct_graphics, formats: ?*Formats) ?[*:0]const u8 {
    const gpu = Graphics.from(opaque_graphics).?;
    const display = gpu.display;
    const extensions: [*:0]const u8 = c.eglQueryString(display, c.EGL_EXTENSIONS) orelse return null;
    if (!has(extensions, "EGL_EXT_image_dma_buf_import_modifiers")) return null;
    const query = load(c.PFNEGLQUERYDISPLAYATTRIBEXTPROC, "eglQueryDisplayAttribEXT");
    const modifiers = load(c.PFNEGLQUERYDMABUFMODIFIERSEXTPROC, "eglQueryDmaBufModifiersEXT");
    gpu.create = load(c.PFNEGLCREATEIMAGEKHRPROC, "eglCreateImageKHR");
    gpu.destroy = load(c.PFNEGLDESTROYIMAGEKHRPROC, "eglDestroyImageKHR");
    gpu.bind = load(c.PFNGLEGLIMAGETARGETTEXTURE2DOESPROC, "glEGLImageTargetTexture2DOES");
    if (has(extensions, "EGL_ANDROID_native_fence_sync"))
        gpu.export_fence = load(c.PFNEGLDUPNATIVEFENCEFDANDROIDPROC, "eglDupNativeFenceFDANDROID");
    if (query == null or modifiers == null or gpu.create == null or gpu.destroy == null or gpu.bind == null) return null;
    var device: c.EGLAttrib = 0;
    if (query.?(display, c.EGL_DEVICE_EXT, &device) == 0 or device == 0) return null;
    const path = renderNode(@ptrFromInt(@as(usize, @intCast(device)))) orelse return null;
    for ([_]u32{ c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XRGB8888, c.DRM_FORMAT_ABGR8888, c.DRM_FORMAT_XBGR8888 }) |format| {
        if (!collect(display, formats, modifiers.?, format)) return null;
    }
    return path;
}

pub fn sampling() void {
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
}

export fn gpu_import(opaque_graphics: ?*c.struct_graphics, params: *const c.struct_dma_layout, target: bool) ?*c.struct_gpu_image {
    const gpu = Graphics.from(opaque_graphics).?;
    // Some GLES drivers cannot attach an X2R10G10B10 texture. The encode
    // writes opaque alpha, so expose the two unused bits as alpha to EGL.
    const format: u32 = if (target and params.format == c.DRM_FORMAT_XRGB2101010) c.DRM_FORMAT_ARGB2101010 else params.format;
    const image = c.scene_dma_image(gpu.create, gpu.display, params.width, params.height, format, params.modifier, @intCast(params.planes), &params.fd, &params.offset, &params.stride, c.EGL_NONE, c.EGL_NONE) orelse return null;
    var texture: c.GLuint = undefined;
    c.glGenTextures(1, &texture);
    c.glBindTexture(c.GL_TEXTURE_2D, texture);
    sampling();
    gpu.bind.?(c.GL_TEXTURE_2D, image);
    _ = gpu.destroy.?(gpu.display, image);
    if (c.glGetError() == c.GL_NO_ERROR) {
        if (alloc.create(Image)) |result| {
            result.* = .{ .name = texture, .width = params.width, .height = params.height, .fd = if (target) std.c.fcntl(params.fd[0], c.F_DUPFD_CLOEXEC, @as(c_int, 0)) else -1 };
            return @ptrCast(result);
        } else |_| {}
    }
    c.glDeleteTextures(1, &texture);
    return null;
}

export fn gpu_drop(dropped: ?*c.struct_gpu_image) void {
    if (dropped == null) return;
    const image = Image.from(dropped);
    if (image.fd >= 0) _ = std.c.close(image.fd);
    c.glDeleteTextures(1, &image.name);
    alloc.destroy(image);
}

fn forget(_: ?*c.pixman_image_t, data: ?*anyopaque) callconv(.c) void {
    const texture: *Texture = @ptrCast(@alignCast(data.?));
    c.glDeleteTextures(1, &texture.name);
    alloc.destroy(texture);
}

pub fn attachment(image: ?*c.pixman_image_t) ?*Texture {
    return @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image)));
}

// Bind the texture for a client image, uploading it on first use. Returns
// whether its rows run from bottom to top.
pub fn bindClient(image: ?*c.pixman_image_t) ?bool {
    if (attachment(image)) |texture| {
        c.glBindTexture(c.GL_TEXTURE_2D, if (texture.image) |imported| Image.from(imported).name else texture.name);
        return texture.inverted;
    }
    const texture = alloc.create(Texture) catch return null;
    texture.* = .{};
    c.glGenTextures(1, &texture.name);
    c.glBindTexture(c.GL_TEXTURE_2D, texture.name);
    sampling();
    // Owned images are tight ARGB words. GL_BGRA_EXT describes their byte
    // order on little-endian hosts. A rejected format falls back for this frame.
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_BGRA_EXT, c.pixman_image_get_width(image), c.pixman_image_get_height(image), 0, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, c.pixman_image_get_data(image));
    c.pixman_image_set_destroy_function(image, forget, texture);
    texture.uploaded = c.glGetError() == c.GL_NO_ERROR;
    return if (texture.uploaded) false else null;
}
