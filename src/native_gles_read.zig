// Copy finished GL pixels back into Pixman images.
const std = @import("std");
const c = @import("native_scene");
const images = @import("native_gles_image.zig");
const Graphics = @import("native_gles.zig").Graphics;
const Box = c.struct_rediwm_snap;
const Pixels = ?*c.pixman_image_t;

// GLES2 headers need not define the GLES3 core token. It is used only when
// pack_rows confirms a GLES3 context.
const pack_row_length = 0x0D02;

fn wide(value: c_int) usize {
    return @intCast(value);
}

// Without a renderer state, only portable readback of whole images works.
pub fn readPixels(image: Pixels, area: Box, graphics: ?*Graphics) bool {
    // The private context uses a zero pack row length outside readback.
    // On little-endian hosts BGRA bytes already form Pixman ARGB words.
    const stride = @divTrunc(c.pixman_image_get_stride(image), 4);
    const dest = c.pixman_image_get_data(image) + wide(area.y * stride + area.x);
    var packed_rows = dest;
    const partial = area.width != stride and area.height > 1;
    const bgra = if (graphics) |gpu| gpu.read_bgra else false;
    const strided = partial and bgra and graphics.?.pack_rows;
    if (partial and !strided) {
        const gpu = graphics orelse return false;
        packed_rows = gpu.reserve(wide(area.width) * wide(area.height)) orelse return false;
    }
    if (strided) c.glPixelStorei(pack_row_length, stride);
    c.glReadPixels(area.x, area.y, area.width, area.height, if (bgra) c.GL_BGRA_EXT else c.GL_RGBA, c.GL_UNSIGNED_BYTE, packed_rows);
    if (strided) c.glPixelStorei(pack_row_length, 0);
    const status = c.glGetError();
    // Some drivers advertise BGRA but restrict the format/type pair on
    // this attachment. Retry once using the portable GLES pair.
    if (bgra and (status == c.GL_INVALID_OPERATION or status == c.GL_INVALID_ENUM)) {
        graphics.?.read_bgra = false;
        return readPixels(image, area, graphics);
    }
    if (status != c.GL_NO_ERROR) return false;
    if (bgra and packed_rows == dest) return true;
    const width = wide(area.width);
    for (0..wide(area.height)) |y| {
        const from = packed_rows + y * width;
        const to = dest + y * wide(stride);
        if (bgra) @memcpy(to[0..width], from) else for (to[0..width], from) |*word, rgba| word.* = swapRedBlue(rgba);
    }
    return true;
}

fn swapRedBlue(word: u32) u32 {
    return word & 0xff00ff00 | (word & 0xff) << 16 | (word >> 16 & 0xff);
}

// A frame failure can switch to Pixman while earlier imported buffers are
// still in the tree. Only then populate their software backing.
export fn gpu_materialize(image: Pixels) bool {
    const texture = images.attachment(image) orelse return true;
    if (texture.buffer == null or texture.copied) return true;
    var previous: c.GLint = undefined;
    var framebuffer: c.GLuint = undefined;
    c.glGetIntegerv(c.GL_FRAMEBUFFER_BINDING, &previous);
    c.glGenFramebuffers(1, &framebuffer);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, framebuffer);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, images.Image.from(texture.image).name, 0);
    const extent: Box = .{ .width = c.pixman_image_get_width(image), .height = c.pixman_image_get_height(image) };
    const ok = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE and readPixels(image, extent, null);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, @intCast(previous));
    c.glDeleteFramebuffers(1, &framebuffer);
    if (!ok) return false;
    if (texture.inverted) flip(c.pixman_image_get_data(image), wide(extent.width), wide(extent.height));
    texture.copied = true;
    return true;
}

fn flip(pixels: [*]u32, width: usize, height: usize) void {
    for (0..height / 2) |y| {
        const top = pixels[y * width ..][0..width];
        const bottom = pixels[(height - y - 1) * width ..][0..width];
        for (top, bottom) |*a, *b| std.mem.swap(u32, a, b);
    }
}
