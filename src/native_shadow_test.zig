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
    for ([_]f32{ 1, 1.5 }) |scale| {
        shadow.sync(tree, box, 9, scale, false);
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
            const d = c.rediwm_sd_rounded_box(x, y, 0, 8, 120, 80, &radii);
            const edge = c.rediwm_sd_rounded_box(x, y, 0, 0, 120, 80, &radii);
            const t = std.math.clamp(1 - d / 24, 0, 1);
            const a: u32 = @intFromFloat(@round(127.5 * t * t * (3 - 2 * t) * std.math.clamp(0.5 + edge * scale, 0, 1)));
            assert(canvas[i] == a * 0x01010000);
            count += 1;
        }
        const image = shadow.views[0].buffer.*.image;
        box.x += 3;
        shadow.sync(tree, box, 9, scale, false);
        assert(image == shadow.views[0].buffer.*.image);
    }
    shadow.sync(tree, box, 9, 1, true);
    for (&shadow.views) |*v| assert(!v.buffer.*.node.enabled and v.buffer.*.image == null);
    std.debug.print("shadow: {d} exact pixels, reuse and disable OK\n", .{count});
}
