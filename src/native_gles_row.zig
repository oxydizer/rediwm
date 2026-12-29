//! The Cover Flow row as one picture for the scene. Cards are composed into a
//! private texture (`Graphics.stageRow`); only a complete one is handed out, as
//! the content of an ordinary shell leaf. The two pictures alternate, so a
//! refused row leaves the one on screen as it was.
const std = @import("std");
const c = @import("native_scene");
const Graphics = @import("native_gles.zig").Graphics;
const images = @import("native_gles_image.zig");
const RetainedCard = @import("native_preview.zig").RetainedCard;
const Server = c.struct_server;
const alloc = std.heap.c_allocator;

const Picture = struct {
    image: ?*c.pixman_image_t = null,
    framebuffer: c.GLuint = 0,

    fn deinit(self: *Picture) void {
        if (self.framebuffer != 0) c.glDeleteFramebuffers(1, &self.framebuffer);
        // The texture goes with the last reference to the image.
        if (self.image) |image| _ = c.pixman_image_unref(image);
        self.* = .{};
    }

    fn fits(self: *const Picture, width: c_int, height: c_int) bool {
        const image = self.image orelse return false;
        return c.pixman_image_get_width(image) == width and c.pixman_image_get_height(image) == height;
    }

    fn create(self: *Picture, width: c_int, height: c_int) bool {
        self.deinit();
        // Its own pixels stay blank: software rendering shows no row.
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return false;
        self.image = image;
        const texture = alloc.create(c.struct_texture) catch return false;
        texture.* = .{ .uploaded = true, .rendered = true };
        c.glGenTextures(1, &texture.name);
        c.glBindTexture(c.GL_TEXTURE_2D, texture.name);
        images.sampling();
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, width, height, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        images.attach(image, texture);
        c.glGenFramebuffers(1, &self.framebuffer);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.framebuffer);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, texture.name, 0);
        return c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE and c.glGetError() == c.GL_NO_ERROR;
    }
};

pub const Row = struct {
    pictures: [2]Picture = @splat(.{}),
    shown: usize = 0,

    pub fn deinit(self: *Row) void {
        for (&self.pictures) |*picture| picture.deinit();
    }
};

/// Null without a complete row. Without a `frame` it frees the pictures. The
/// image is borrowed until the row after the next.
pub fn render(raw: [*c]Server, deck: ?*anyopaque, frame: [*c]const c.struct_native_card_row) callconv(.c) ?*c.pixman_image_t {
    const server: *Server = raw;
    const self = Graphics.from(server.graphics) orelse return null;
    if (self.context == null or self.context != c.eglGetCurrentContext()) return null;
    if (frame == null) {
        self.row.deinit();
        c.card_retire(&self.card_target);
        return null;
    }
    if (self.disabled or deck == null or frame.*.head >= server.head_count) return null;
    const head = &server.heads[frame.*.head];
    if (head.hdr_white != 0) return null;
    const pixels = c.output_pixels(head, frame.*.area);
    if (pixels.width <= 0 or pixels.height <= 0 or pixels.width > 4096 or pixels.height > 4096) return null;
    const retained: *RetainedCard = @ptrCast(@alignCast(deck.?));
    const width = self.width;
    const height = self.height;
    defer {
        // Back to what the ordinary passes expect, and to no borrowed window.
        retained.deck.clear();
        self.width = width;
        self.height = height;
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.framebuffer);
    }
    const next = 1 - self.row.shown;
    const picture = &self.row.pictures[next];
    if (!picture.fits(pixels.width, pixels.height) and !picture.create(pixels.width, pixels.height)) {
        picture.deinit();
        _ = c.glGetError();
        return null;
    }
    self.width = pixels.width;
    self.height = pixels.height;
    const lease = true;
    const scale = @as(f64, @floatFromInt(head.mode.scale)) / c.SCALE_UNIT;
    self.beginReads();
    defer self.holdPrivateReads(server);
    if (!self.stageRow(retained, server, &lease, frame, scale, @floatFromInt(frame.*.area.x), @floatFromInt(frame.*.area.y), picture.framebuffer)) return null;
    self.row.shown = next;
    return picture.image;
}
