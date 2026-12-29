// EGL device selection and DMA-BUF images for the native GLES renderer.
const std = @import("std");
const c = @import("native_scene");
const Graphics = @import("native_gles.zig").Graphics;
const alloc = std.heap.c_allocator;
const Formats = c.struct_dma_formats;
const Texture = c.struct_texture;
const retired = @import("native_gles_retired.zig");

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

pub fn clientFilter(linear: bool) void {
    const filter: c_int = if (linear) c.GL_LINEAR else c.GL_NEAREST;
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, filter);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, filter);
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
    if (!retired.retire(texture)) {
        const owner = if (texture.retire_context_epoch != 0) retired.owns(texture) else texture.upload_context == null or c.eglGetCurrentContext() == texture.upload_context;
        if (owner) c.glDeleteTextures(1, &texture.name);
    }
    alloc.destroy(texture);
}

/// Gives `image` a texture of its own, deleted with it.
pub fn attach(image: *c.pixman_image_t, texture: *Texture) void {
    c.pixman_image_set_destroy_function(image, forget, texture);
}

pub fn attachment(image: ?*c.pixman_image_t) ?*Texture {
    return @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image)));
}

// Explicit qualification only: compare all channels of both immutable
// textures to their owned CPU images. Readback is never enabled in timing.
fn exactTexture(name: c.GLuint, pixels: *c.pixman_image_t) bool {
    const width = c.pixman_image_get_width(pixels);
    const height = c.pixman_image_get_height(pixels);
    const count = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    const result = alloc.alloc(u32, count) catch return false;
    defer alloc.free(result);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, name, 0);
    if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) return false;
    c.glReadPixels(0, 0, width, height, c.GL_RGBA, c.GL_UNSIGNED_BYTE, result.ptr);
    if (c.glGetError() != c.GL_NO_ERROR) return false;
    const mask: u32 = if (c.pixman_image_get_format(pixels) == c.PIXMAN_x8r8g8b8) 0x00ffffff else 0xffffffff;
    for (result, c.pixman_image_get_data(pixels)[0..count]) |rgba, expected| {
        const argb = rgba & 0xff00ff00 | (rgba & 0xff) << 16 | (rgba >> 16 & 0xff);
        if (argb & mask != expected & mask) return false;
    }
    return true;
}

// Copy the immutable predecessor on the same context's command stream.
// The old image retains its own name and pixels even while GPU reads are
// outstanding. A private FBO cannot change the caller's draw attachment.
fn copyPatch(image: *c.pixman_image_t, texture: *Texture) bool {
    const source = attachment(texture.upload_source) orelse return false;
    const context = c.eglGetCurrentContext();
    if (context == null or source.upload_context != context or !source.uploaded or source.name == 0 or
        source.buffer != null or source.image != null or source.upload_source != null or source.inverted) return false;
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    if (width <= 0 or height <= 0 or width > 16384 or height > 16384 or
        c.pixman_image_get_width(texture.upload_source) != width or c.pixman_image_get_height(texture.upload_source) != height or
        c.pixman_image_get_format(texture.upload_source) != c.pixman_image_get_format(image) or
        c.pixman_image_get_stride(texture.upload_source) != width * 4 or c.pixman_image_get_stride(image) != width * 4) return false;
    const patch = texture.upload_patch;
    if (patch.x < 0 or patch.y < 0 or patch.width < 0 or patch.height < 0 or
        patch.x > width or patch.y > height or patch.width > width - patch.x or patch.height > height - patch.y) return false;
    const pixels = @as(usize, @intCast(patch.width)) * @as(usize, @intCast(patch.height));
    if (pixels > 16384 or pixels * 4 > @as(usize, @intCast(width)) * @as(usize, @intCast(height))) return false;
    const patch_pixels = alloc.alloc(u32, pixels) catch return false;
    defer alloc.free(patch_pixels);
    const rows = c.pixman_image_get_data(image);
    const wide: usize = @intCast(width);
    const patch_width: usize = @intCast(patch.width);
    for (0..@intCast(patch.height)) |y| {
        const offset = (@as(usize, @intCast(patch.y)) + y) * wide + @as(usize, @intCast(patch.x));
        @memcpy(patch_pixels[y * patch_width ..][0..patch_width], rows[offset..][0..patch_width]);
    }
    // This private ES2 renderer exclusively uses GL_FRAMEBUFFER (its
    // draw/read bindings are the same). It does not touch active texture,
    // pixel-store, viewport or scissor here. The new texture remains bound
    // by design, exactly like the ordinary bindClient contract.
    var previous: c.GLint = 0;
    var framebuffer: c.GLuint = 0;
    c.glGetIntegerv(c.GL_FRAMEBUFFER_BINDING, &previous);
    c.glGenFramebuffers(1, &framebuffer);
    if (framebuffer == 0) return false;
    defer {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, @intCast(previous));
        c.glDeleteFramebuffers(1, &framebuffer);
    }
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, framebuffer);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, source.name, 0);
    if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) return false;
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_BGRA_EXT, width, height, 0, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, null);
    // Count the submitted copy even if the driver rejects it or a later
    // patch/proof fails. The fallback must not hide attempted GPU traffic.
    texture.gpu_copy_bytes = @as(u64, @intCast(width)) * @as(u64, @intCast(height)) * 4;
    c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, 0, 0, width, height);
    if (c.glGetError() != c.GL_NO_ERROR) return false;
    if (pixels > 0) {
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, patch.x, patch.y, patch.width, patch.height, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, patch_pixels.ptr);
        texture.uploaded_bytes = @as(u64, @intCast(pixels)) * 4;
        if (c.glGetError() != c.GL_NO_ERROR) return false;
    }
    if (std.c.getenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) {
            // Read back the source after the copy as well as the new target;
            // any write to the source or wrong patch/alpha must fail.
            texture.partial_proof = true;
            if (!exactTexture(source.name, texture.upload_source.?) or !exactTexture(texture.name, image)) {
                texture.partial_proof_failed = true;
                return false;
            }
        }
    }
    texture.partial_upload = true;
    return true;
}

// A claim transfers a name whose last Pixman reference has vanished and
// whose EGL completion fence is already signaled. No source image is held,
// and no GPU-copy command is submitted. Patch only the exact dirty union.
fn patchRetired(image: *c.pixman_image_t, texture: *Texture, claim: retired.Claim) bool {
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    if (width != texture.retire_width or height != texture.retire_height or
        c.pixman_image_get_format(image) != texture.retire_format or
        c.pixman_image_get_stride(image) != width * 4) return false;
    const patch = claim.patch;
    const pixels = @as(usize, @intCast(patch.width)) * @as(usize, @intCast(patch.height));
    const packed_pixels = alloc.alloc(u32, pixels) catch return false;
    defer alloc.free(packed_pixels);
    const rows = c.pixman_image_get_data(image);
    const wide: usize = @intCast(width);
    const patch_width: usize = @intCast(patch.width);
    for (0..@intCast(patch.height)) |y| {
        const offset = (@as(usize, @intCast(patch.y)) + y) * wide + @as(usize, @intCast(patch.x));
        @memcpy(packed_pixels[y * patch_width ..][0..patch_width], rows[offset..][0..patch_width]);
    }
    c.glBindTexture(c.GL_TEXTURE_2D, texture.name);
    if (pixels != 0) {
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, patch.x, patch.y, patch.width, patch.height, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, packed_pixels.ptr);
        texture.uploaded_bytes = @as(u64, @intCast(pixels)) * 4;
    }
    if (c.glGetError() != c.GL_NO_ERROR) return false;
    if (std.c.getenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) {
            texture.partial_proof = true;
            var previous: c.GLint = 0;
            var framebuffer: c.GLuint = 0;
            c.glGetIntegerv(c.GL_FRAMEBUFFER_BINDING, &previous);
            c.glGenFramebuffers(1, &framebuffer);
            if (framebuffer == 0) {
                texture.partial_proof_failed = true;
                return false;
            }
            defer {
                c.glBindFramebuffer(c.GL_FRAMEBUFFER, @intCast(previous));
                c.glDeleteFramebuffers(1, &framebuffer);
            }
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, framebuffer);
            if (!exactTexture(texture.name, image)) {
                texture.partial_proof_failed = true;
                return false;
            }
        }
    }
    texture.partial_upload = true;
    return true;
}

pub fn needsUpload(image: ?*c.pixman_image_t) bool {
    const texture = attachment(image) orelse return true;
    return texture.upload_source != null or texture.retire_pending or
        (texture.retire_context_epoch != 0 and !retired.owns(texture));
}

// Bind the texture for a client image, uploading it on first use. Returns
// whether its rows run from bottom to top.
pub fn bindClient(image: ?*c.pixman_image_t) ?bool {
    const existing = attachment(image);
    if (existing) |texture| {
        if (texture.retire_context_epoch != 0 and !retired.owns(texture)) {
            // The old context owns the dead name even when a driver
            // recycles its EGL handle. Reupload from the immutable CPU
            // backing without deleting that name in the new context.
            texture.name = 0;
            texture.uploaded = false;
            texture.uploaded_bytes = 0;
            texture.gpu_copy_bytes = 0;
            texture.partial_upload = false;
            texture.partial_proof = false;
            texture.partial_proof_failed = false;
            texture.retire_pending = true;
            texture.retire_context_epoch = 0;
        }
        if (texture.upload_source == null and !texture.retire_pending) {
            c.glBindTexture(c.GL_TEXTURE_2D, if (texture.image) |imported| Image.from(imported).name else texture.name);
            return texture.inverted;
        }
    }
    const texture = existing orelse (alloc.create(Texture) catch return null);
    if (existing == null) texture.* = .{};
    const retiring = texture.retire_pending;
    var reused = false;
    if (retiring) {
        if (c.glGetError() != c.GL_NO_ERROR) return null;
        if (retired.claim(texture)) |claim| {
            texture.name = claim.name;
            reused = patchRetired(image.?, texture, claim);
            retired.outcome(reused, texture.partial_proof_failed);
            if (!reused) {
                _ = c.glGetError();
                c.glDeleteTextures(1, &texture.name);
                texture.name = 0;
            }
        }
        texture.retire_pending = false;
    }
    if (!reused) {
        c.glGenTextures(1, &texture.name);
        c.glBindTexture(c.GL_TEXTURE_2D, texture.name);
        sampling();
    }
    const partial = texture.upload_source != null;
    if (partial and c.glGetError() != c.GL_NO_ERROR) {
        c.glDeleteTextures(1, &texture.name);
        texture.name = 0;
        return null;
    }
    const copied = if (partial) copyPatch(image.?, texture) else false;
    if (partial) {
        // Hold the predecessor until copy commands are queued. GL object
        // deletion is ordered after earlier reads on the same context.
        _ = c.pixman_image_unref(texture.upload_source);
        texture.upload_source = null;
        if (!copied) {
            // Drop failed partial storage and retry a fresh full allocation.
            _ = c.glGetError();
            c.glDeleteTextures(1, &texture.name);
            c.glGenTextures(1, &texture.name);
            c.glBindTexture(c.GL_TEXTURE_2D, texture.name);
            sampling();
        }
    }
    if (!copied and !reused) {
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_BGRA_EXT, c.pixman_image_get_width(image), c.pixman_image_get_height(image), 0, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, c.pixman_image_get_data(image));
        texture.uploaded_bytes +|= @as(u64, @intCast(c.pixman_image_get_width(image))) * @as(u64, @intCast(c.pixman_image_get_height(image))) * 4;
    }
    c.pixman_image_set_destroy_function(image, forget, texture);
    texture.uploaded = c.glGetError() == c.GL_NO_ERROR;
    const copy_mode = if (std.c.getenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD")) |value|
        std.mem.eql(u8, std.mem.span(value), "1")
    else
        false;
    if (copy_mode or retiring) {
        texture.upload_context = c.eglGetCurrentContext();
        if (retiring) texture.retire_context_epoch = retired.contextEpoch();
        if (!texture.uploaded) {
            // Never cache a failed upload on the experimental path.
            c.pixman_image_set_destroy_function(image, null, null);
            forget(image, texture);
            return null;
        }
    }
    return if (texture.uploaded) false else null;
}
