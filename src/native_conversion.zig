// CPU capture and Pixman share the shader's column-major gamut transform.
const std = @import("std");
const c = @import("native_scene");
extern fn powf(f32, f32) f32;

const to_709 = blk: {
    @setEvalBranchQuota(100000);
    const source = @embedFile("shaders/matrices.glsl");
    const key = "#define BT2020_TO_BT709 mat3(";
    const start = std.mem.indexOf(u8, source, key).? + key.len;
    var values = std.mem.tokenizeAny(u8, source[start..std.mem.indexOfPos(u8, source, start, ")").?], ", ");
    var matrix: [9]f32 = undefined;
    for (&matrix) |*value| value.* = std.fmt.parseFloat(f32, values.next().?) catch @compileError("invalid shader matrix");
    if (values.next() != null) @compileError("expected nine shader coefficients");
    break :blk matrix;
};
const peak_nits: f32 = 10000;
const white: f32 = 203;

export fn color_apply(surface: *c.struct_surface, update: *const c.struct_update) bool {
    const old = surface.color;
    surface.color = update.color;
    if (surface.converted) |image| _ = c.pixman_image_unref(image);
    surface.converted = null;
    surface.source_matrix = update.matrix;
    return old.transfer != update.color.transfer or old.wide != update.color.wide;
}

fn converts(surface: ?*const c.struct_surface) bool {
    const s = surface orelse return false;
    return s.color.transfer != c.TRANSFER_GAMMA22 or s.color.wide;
}

export fn color_uniforms(view: *const c.struct_scene_view, params: *[4]f32, hdr_white: f32) bool {
    const source = if (view.preview_source != null) view.preview_source else view.surface;
    if (!converts(source)) return false;
    const color = source.*.color;
    params.* = .{ @floatFromInt(color.transfer), if (color.wide) 1 else 0, peak_nits / (if (hdr_white > 0) hdr_white else white), if (hdr_white > 0) 0 else 1 };
    return true;
}

fn linear(signal: f32, transfer: c.enum_transfer) f32 {
    return switch (transfer) {
        c.TRANSFER_SRGB => if (signal <= 0.04045) signal / 12.92 else powf((signal + 0.055) / 1.055, 2.4),
        c.TRANSFER_PQ => blk: {
            const v = powf(signal, 1.0 / 78.84375);
            break :blk powf(@max(v - 0.8359375, 0) / (18.8515625 - 18.6875 * v), 1.0 / 0.1593017578125) * (peak_nits / white);
        },
        c.TRANSFER_LINEAR => signal,
        else => powf(signal, 2.2),
    };
}

fn convert(pixel: u32, color: c.struct_color_signal) u32 {
    const alpha: f32 = @floatFromInt(pixel >> 24);
    if (alpha == 0) return 0;
    var rgb: [3]f32 = undefined;
    const shifts = [3]u5{ 16, 8, 0 };
    for (&rgb, shifts) |*channel, shift| {
        const component: f32 = @floatFromInt((pixel >> shift) & 255);
        channel.* = linear(@min(1, component / alpha), color.transfer);
    }
    if (color.wide) {
        const input = rgb;
        for (&rgb, 0..) |*channel, i| channel.* = to_709[i] * input[0] + to_709[i + 3] * input[1] + to_709[i + 6] * input[2];
    }
    var scale: f32 = 1;
    if (color.transfer == c.TRANSFER_PQ or color.transfer == c.TRANSFER_LINEAR) {
        const peak = @max(rgb[0], rgb[1], rgb[2]);
        if (peak > 0.75) scale = (1 - 0.0625 / (peak - 0.5)) / peak;
    }
    var result = pixel & 0xff000000;
    for (rgb, shifts) |channel, shift| {
        const encoded = powf(@min(1, @max(0, channel * scale)), 1.0 / 2.2);
        result |= @as(u32, @intFromFloat(@round(encoded * alpha))) << shift;
    }
    return result;
}

fn row(image: ?*c.pixman_image_t, y: usize) [*c]u32 {
    const stride = @divTrunc(c.pixman_image_get_stride(image), 4);
    const offset = y * @abs(stride);
    const data = c.pixman_image_get_data(image);
    return if (stride < 0) data - offset else data + offset;
}

export fn color_software(view: *c.struct_scene_view) ?*c.pixman_image_t {
    const image = view.buffer.*.image;
    if (!converts(view.surface)) return image;
    const surface: *c.struct_surface = view.surface;
    if (surface.converted) |cached| return cached;
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    const result = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return null;
    if (c.pixman_image_set_transform(result, &surface.source_matrix) == 0) {
        _ = c.pixman_image_unref(result);
        return null;
    }
    const mask: u32 = if (c.pixman_image_get_format(image) == c.PIXMAN_x8r8g8b8) 0xff000000 else 0;
    var previous: u32 = 0;
    var converted: u32 = 0;
    for (0..@intCast(height)) |y| {
        const src = row(image, y);
        const dst = row(result, y);
        for (0..@intCast(width)) |x| {
            const pixel = src[x] | mask;
            if (pixel != previous) converted = convert(pixel, surface.color);
            previous = pixel;
            dst[x] = converted;
        }
    }
    surface.converted = result;
    return result;
}
