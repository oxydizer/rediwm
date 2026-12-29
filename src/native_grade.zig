//! Match shaped.frag.glsl grade() in premultiplied SDR. Blit the sampled
//! leaf alone: grading the framebuffer would also darken everything behind
//! translucent pixels. Never mutate a client or a shared preview image.
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;
const Image = ?*c.pixman_image_t;

fn channel(value: u8, luma: f32, amount: f32) u32 {
    const x: f32 = @floatFromInt(value);
    return @intFromFloat(@round((luma * amount + x * (1 - amount)) * (1 - amount)));
}

fn grade(pixel: u32, amount: f32) u32 {
    const r: u8 = @truncate(pixel >> 16);
    const g: u8 = @truncate(pixel >> 8);
    const b: u8 = @truncate(pixel);
    const luma = 0.213 * @as(f32, @floatFromInt(r)) + 0.715 * @as(f32, @floatFromInt(g)) + 0.072 * @as(f32, @floatFromInt(b));
    return (pixel & 0xff000000) | (channel(r, luma, amount) << 16) | (channel(g, luma, amount) << 8) | channel(b, luma, amount);
}

pub fn blit(view: *const c.struct_scene_view, image: Image, mask: Image, target: Image, source: Box, destination: Box) bool {
    const amount = view.item.content.dim_brightness;
    if (destination.width <= 0 or destination.height <= 0) return true;
    const local: Box = .{ .width = destination.width, .height = destination.height };
    const scratch = if (amount > 0) c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, local.width, local.height, null, 0) orelse return false else null;
    defer if (scratch) |tmp| {
        _ = c.pixman_image_unref(tmp);
    };
    const dst = if (scratch != null) local else destination;
    const out = scratch orelse target;
    const matrix = if (view.surface != null) &view.surface.*.source_matrix else null;
    const ok = if (view.physical_raster)
        @import("native_shell_raster.zig").blit(image, mask, out, source, dst, view.item.width, view.item.height)
    else
        c.output_blit(image, mask, out, matrix, source, dst);
    if (!ok) return false;
    if (scratch) |tmp| {
        const pixels = c.pixman_image_get_data(tmp);
        const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(tmp), 4));
        for (0..@intCast(local.height)) |y| {
            for (pixels[y * stride ..][0..@intCast(local.width)]) |*p| p.* = grade(p.*, amount);
        }
        c.pixman_image_composite32(c.PIXMAN_OP_OVER, tmp, null, target, 0, 0, 0, 0, destination.x, destination.y, local.width, local.height);
    }
    return true;
}
