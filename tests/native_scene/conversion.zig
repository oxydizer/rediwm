const c = @import("native_scene");
const expect = @import("std").testing.expect;

test "software cache, padded rows, alpha and SDR/HDR uniforms" {
    var pixels = [_]u32{ 0, 0x80402010, 0xff00ff00, 0, 0xffffffff, 0xff808080, 0xffff0000, 0 };
    var surface: c.struct_surface = .{};
    var update: c.struct_update = .{};
    c.pixman_transform_init_identity(&update.matrix);
    var buffer: c.struct_rediwm_buffer = .{};
    var view: c.struct_scene_view = .{ .surface = &surface, .buffer = &buffer };
    var params: [4]f32 = undefined;
    try expect(!c.color_uniforms(&view, &params, 0));
    var hash: u64 = 0;
    for ([_]c.pixman_format_code_t{ c.PIXMAN_a8r8g8b8, c.PIXMAN_x8r8g8b8 }) |format| {
        buffer.image = c.pixman_image_create_bits(format, 3, 2, &pixels, 16).?;
        defer _ = c.pixman_image_unref(buffer.image);
        try expect(c.color_software(&view) == buffer.image);
        for ([_]u32{ c.TRANSFER_SRGB, c.TRANSFER_PQ, c.TRANSFER_LINEAR, c.TRANSFER_GAMMA22 }) |transfer| {
            update.color = .{ .wide = true, .transfer = transfer };
            try expect(c.color_apply(&surface, &update));
            try expect(c.color_uniforms(&view, &params, 0) and params[3] == 1 and params[2] == @as(f32, 10000.0 / 203.0));
            try expect(c.color_uniforms(&view, &params, 500) and params[3] == 0 and params[2] == 20);
            try expect(params[0] == @as(f32, @floatFromInt(transfer)) and params[1] == 1);
            const result = c.color_software(&view).?;
            try expect(result != buffer.image and c.color_software(&view) == result);
            for (c.pixman_image_get_data(result)[0..6]) |pixel| hash = hash *% 31 +% pixel;
            try expect(!c.color_apply(&surface, &update) and surface.converted == null);
        }
        update.color = .{};
        try expect(c.color_apply(&surface, &update));
    }
    // Reference output from color_pixels.c at f7518c96.
    try @import("std").testing.expectEqual(@as(u64, 4256310263938377251), hash);
}
