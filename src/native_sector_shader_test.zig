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

// Compare a clipped region of a real eight-group frame against contains.
// The negative output origin must disappear exactly once in the projection.
export fn circle_frame(payload: *[4][2]f32, hits: [*]u8) f32 {
    const layout = @import("switcher/layout.zig");
    const clip = @import("native_frame_clip.zig");
    const at = layout.Frame.init(360, 8, 0, 0, 0, 1, 1).place(0, 0).?;
    const s = at.sector;
    const spec: c.struct_desktop_sector = .{ .x = s.x, .y = s.y, .width = s.width, .height = s.height, .arc = .{ .center = s.arc.center, .radii = s.arc.radii, .axis = s.arc.axis, .half_angle = s.arc.half_angle } };
    const resolved = @import("native_circle_clip.zig").resolve(spec, .{ .x = s.x - 480, .y = s.y + 20, .width = s.width, .height = s.height }, true, 1);
    const shape = clip.logical(&resolved);
    if (shape.box.x != s.x - 480 or shape.box.y != s.y + 20 or shape.sector_border != 2) return 0;
    payload.* = clip.sectorUniforms(shape);
    for (0..96 * 96) |i| hits[i] = @intFromBool(layout.contains(s, @as(f64, @floatFromInt(s.x)) + @as(f64, @floatFromInt(i % 96)) + 0.5, @as(f64, @floatFromInt(s.y)) + @as(f64, @floatFromInt(i / 96)) + 0.5));
    return shape.sector_height;
}
