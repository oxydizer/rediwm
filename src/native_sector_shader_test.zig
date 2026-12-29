//! Feed the real Clint crop/transform into the surfaceless shader replay.
const c = @import("native_scene");
const mapping = @import("native_texture_mapping.zig");

export fn sector_coords(out: *[8]f32, transform: u32, inverted: bool) bool {
    var buffer: c.struct_rediwm_buffer = .{
        .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 128, 128, null, 0) orelse return false,
    };
    defer _ = c.pixman_image_unref(buffer.image);
    var view: c.struct_scene_view = .{ .buffer = &buffer, .preview_layer = true };
    view.item.width = 96;
    view.item.height = 96;
    view.item.content.transform = transform;
    view.item.content.src_box = .{ .x = 16, .y = 24, .width = 96, .height = 80 };
    const draw: c.struct_scene_draw = .{
        .view = &view,
        .source = .{ .x = 8, .y = 12, .width = 72, .height = 64 },
        .target = .{ .width = 72, .height = 64 },
    };
    out.* = mapping.sectorCoords(&draw, inverted) orelse return false;
    return true;
}
