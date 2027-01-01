//! Linked boundary between Classic's sampled circular cards and Clint's
//! flat analytic clip. This exercises Pixman without enabling a new style.
const std = @import("std");
const c = @import("native_scene");
const layout = @import("switcher/layout.zig");
const clip = @import("native_frame_clip.zig");
const expect = std.testing.expect;

fn number(x: anytype) f64 {
    return @floatFromInt(x);
}

fn check(frame: layout.Frame, group: usize, depth: f64) !void {
    const card = frame.place(group, depth).?;
    const s = card.sector;
    const spec: c.struct_rediwm_clip_spec = .{
        .width = s.width,
        .height = s.height,
        .sector = .{
            .center = s.arc.center,
            .radii = s.arc.radii,
            .axis = s.arc.axis,
            .half_angle = s.arc.half_angle,
        },
    };
    // Place the panel on a secondary head with a negative layout origin.
    var resolved = c.rediwm_clip_resolve(.{ .scale = 1 }, number(s.x - 911), number(s.y + 53), &spec);
    try expect(clip.supported(&resolved));
    const shape = clip.logical(&resolved);
    try expect(clip.sector(shape) and !clip.filled(shape, shape.box));
    const mask = clip.newMask(shape, shape.box, 1) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(mask);
    const pixels: [*]const u8 = @ptrCast(c.pixman_image_get_data(mask));
    const pitch: usize = @intCast(c.pixman_image_get_stride(mask));
    var inside: usize = 0;
    var outside: usize = 0;
    for (0..@intCast(shape.box.height)) |y| {
        for (0..@intCast(shape.box.width)) |x| {
            const px = number(shape.box.x) + number(x) + 0.5;
            const py = number(shape.box.y) + number(y) + 0.5;
            const alpha = pixels[y * pitch + x];
            // Projection narrows f64 to f32. Only the two nearest alpha
            // levels can straddle the exact half-coverage hit boundary.
            if (alpha == 127 or alpha == 128) continue;
            const hit = layout.contains(s, px + 911, py - 53);
            try expect(hit == (alpha > 127));
            if (hit) inside += 1 else outside += 1;
        }
    }
    try expect(inside > 0 and outside > 0);
    // Each requirement of Classic placeCard must independently fail closed
    // until all renderers implement it. A flat cutout cannot fan a texture.
    resolved.sector_texture_height = layout.previewHeight(s, 1.6);
    try expect(resolved.sector_texture_height > 0 and !clip.supported(&resolved));
    resolved.sector_texture_height = 0;
    resolved.border = 1;
    try expect(!clip.supported(&resolved));
}

test "Classic circular placement and hit follow Clint flat Pixman coverage" {
    const frame = layout.Frame.init(480, 11, 0, 2, 0.27, 0.62, 1);
    for (0..8) |group| try check(frame, group, 0);
    try check(frame, 2, 1.5);
    try expect(frame.place(2, 3) == null and frame.place(8, 0) == null);
    const last = layout.Frame.init(360, 11, 1, 9, -0.5, 0.1, 0.8);
    for (8..11) |group| try check(last, group, 0);
    try expect(last.place(7, 0) == null and last.place(11, 0) == null);
}

test "only a retained GPU preview accepts mapped sector content and border" {
    var spec: c.struct_rediwm_clip_spec = .{
        .width = 40,
        .height = 40,
        .sector = .{ .center = .{ 20, 20 }, .radii = .{ 5, 17 }, .axis = .{ 0, -1 }, .half_angle = .{ 0.8, 0.6 } },
        .sector_texture_height = 12,
        .border = 2,
        .border_color = .{ 0.5, 0, 0, 0.5 },
    };
    var resolved = c.rediwm_clip_resolve(.{ .scale = 1.25 }, 0, 0, &spec);
    var server: c.struct_server = .{};
    var source: c.struct_surface = .{};
    var view: c.struct_scene_view = .{ .preview_layer = true, .preview_source = &source };
    view.item.clip = &resolved;
    try expect(!clip.drawable(&server, &view));
    server.graphics = @ptrCast(@alignCast(&source));
    try expect(clip.drawable(&server, &view) == (@hasDecl(c, "gles_start") or @hasDecl(c, "vulkan_start")));
    const shape = clip.logical(&resolved);
    try expect(shape.sector_height == 15 and shape.sector_border == 3);
    try std.testing.expectEqualDeep(spec.border_color, shape.sector_color);
    view.preview_layer = false;
    try expect(!clip.drawable(&server, &view));
    view.preview_layer = true;
    view.item.content.sector_rect = .{ 0, 0, 1, 0 };
    try expect(!clip.drawable(&server, &view));
    view.item.content.sector_rect = @splat(0);
    const saved = resolved;
    resolved.sector = .{};
    try expect(!clip.drawable(&server, &view));
    resolved = saved;
    resolved.sector_texture_height = std.math.nan(f64);
    try expect(!clip.drawable(&server, &view));
    spec.glow_radius = 1;
    resolved = c.rediwm_clip_resolve(.{ .scale = 1 }, 0, 0, &spec);
    try expect(!clip.drawable(&server, &view));
}
