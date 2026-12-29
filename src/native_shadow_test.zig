//! Pixel oracle for the same footprint and SDF as scene_pass_test_shading.c.
const std = @import("std");
const c = @import("native_scene");
const ui = @import("ui");
const assert = std.debug.assert;
comptime {
    _ = @import("native_damage.zig");
}
fn n(i: anytype) f64 {
    return @floatFromInt(i);
}
pub fn main() void {
    var shadow: @import("native_shadow.zig") = .{};
    const scene = c.rediwm_scene_create(null, null);
    defer c.rediwm_node_destroy(&scene.*.tree.node);
    const tree: *c.struct_rediwm_tree = c.rediwm_tree_create(&scene.*.tree);
    c.rediwm_node_set_position(&tree.node, -211, 41);
    const client = c.rediwm_buffer_create_bound(tree, null, null);
    ui.theme.global.shadow_follows_light = false;
    ui.theme.global.shadow = .{ 1, 0, 0, 0.5 };
    ui.theme.global.shadow_offset_y = 8;
    ui.theme.global.shadow_size = 24;
    var box: c.struct_rediwm_snap = .{ .width = 120, .height = 80, .x = -215, .y = 37 };
    const radii: [4]f64 = @splat(9);
    var count: usize = 0;
    var cache: ui.window_shape.FrameOutlineCache = .{};
    for ([_][]const u8{ "", "0 0, -0 0, -0 -0, 0 -0, 0 50, 23 50, 23 30, 0 30" }) |text| {
        ui.theme.global.window_shape = text;
        const polygon = cache.frame(.windowed, true, text, 120, 80, 1);
        assert((text.len != 0) == (polygon != null));
        const outline = ui.chrome_frame.Outline.init(9, polygon);
        var spec: c.struct_rediwm_clip_spec = .{ .width = 120, .height = 80, .radii = outline.radii };
        if (polygon) |poly| {
            spec.poly = poly.points;
            spec.poly_count = @intCast(poly.count);
        }
        for ([_]f32{ 1, 1.5 }) |scale| {
            shadow.sync(tree, box, &c.rediwm_clip_resolve(.{ .scale = 1 }, n(box.x), n(box.y), &spec), scale, false);
            assert(tree.children.prev == &client.*.node.link);
            var canvas: [252 * 192]u32 = @splat(0);
            const width: usize = @intFromFloat(168 * scale);
            const height: usize = @intFromFloat(128 * scale);
            for (&shadow.views) |*v| {
                const b = v.buffer.*;
                assert(v.passive and b.node.enabled and v.physical_raster);
                const left: usize = @intFromFloat(n(b.node.x + tree.node.x - box.x + 24) * scale);
                const top: usize = @intFromFloat(n(b.node.y + tree.node.y - box.y + 16) * scale);
                const w: usize = @intCast(c.pixman_image_get_width(b.image));
                const h: usize = @intCast(c.pixman_image_get_height(b.image));
                for (0..h) |row| @memcpy(canvas[(top + row) * width + left ..][0..w], c.pixman_image_get_data(b.image)[row * w ..][0..w]);
            }
            for (0..width * height) |i| {
                const x = (n(i % width) + 0.5) / scale - 24;
                const y = (n(i / width) + 0.5) / scale - 16;
                const d = if (polygon) |poly| ui.window_shape.sdPolygon(poly, x, y - 8) else c.rediwm_sd_rounded_box(x, y, 0, 8, 120, 80, &radii);
                const edge = if (polygon) |poly| ui.window_shape.sdPolygon(poly, x, y) else c.rediwm_sd_rounded_box(x, y, 0, 0, 120, 80, &radii);
                const t = std.math.clamp(1 - d / 24, 0, 1);
                const a: u32 = @intFromFloat(@round(127.5 * t * t * (3 - 2 * t) * std.math.clamp(0.5 + edge * scale, 0, 1)));
                if (canvas[i] != a * 0x01010000) std.debug.panic("shape={s} scale={d} x={d} y={d} got={x} want={x}", .{ text, scale, x, y, canvas[i], a * 0x01010000 });
                count += 1;
            }
            const image = shadow.views[0].buffer.*.image;
            box.x += 3;
            shadow.sync(tree, box, &c.rediwm_clip_resolve(.{ .scale = 1 }, n(box.x), n(box.y), &spec), scale, false);
            assert(image == shadow.views[0].buffer.*.image);
        }
    }
    shadow.sync(tree, box, &@import("native_frame_clip.zig").resolve(box, 0), 1, true);
    for (&shadow.views) |*v| assert(!v.buffer.*.node.enabled and v.buffer.*.image == null);
    std.debug.print("shadow: {d} exact pixels, reuse and disable OK\n", .{count});
}
