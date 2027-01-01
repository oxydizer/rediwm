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
    const radii: [4]f64 = @splat(9);
    var count: usize = 0;
    var cache: ui.window_shape.FrameOutlineCache = .{};
    const canvas = std.heap.c_allocator.alloc(u32, 900 * 900) catch unreachable;
    defer std.heap.c_allocator.free(canvas);
    // Too small to stretch, and stretched. The theme shapes have a notch, a
    // tab on the top edge, and a slanted side that cannot be stretched.
    const Case = struct { width: i32, height: i32, text: []const u8, stretched: bool };
    var box: c.struct_rediwm_snap = .{ .x = -215, .y = 37 };
    for ([_]Case{
        .{ .width = 120, .height = 80, .text = "", .stretched = false },
        .{ .width = 120, .height = 80, .text = "0 0, -0 0, -0 -0, 0 -0, 0 50, 23 50, 23 30, 0 30", .stretched = false },
        .{ .width = 400, .height = 301, .text = "", .stretched = true },
        .{ .width = 403, .height = 300, .text = "0 0, -0 0, -0 -0, 0 -0, 0 50, 23 50, 23 30, 0 30", .stretched = true },
        .{ .width = 500, .height = 300, .text = "0 14, 14 0, 176.5 0, 183.5 7, -14 7, -0 21, -0 -12, -12 -0, 12 -0, 0 -12", .stretched = true },
        .{ .width = 400, .height = 300, .text = "0 0, -0 0, -90 -0, 0 -0", .stretched = false },
    }) |case| for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        ui.theme.global.window_shape = case.text;
        shadow.hide();
        // A stretched shadow is painted for one size and shown at others.
        for ([_]i32{ 0, 1, 37 }) |more| {
            box.width = case.width + more;
            box.height = case.height + if (case.stretched) 2 * more else 0;
            const polygon = cache.frame(.windowed, true, case.text, box.width, box.height, 1);
            assert((case.text.len != 0) == (polygon != null));
            var spec: c.struct_rediwm_clip_spec = .{ .width = box.width, .height = box.height, .radii = ui.chrome_frame.Outline.init(9, polygon).radii };
            if (polygon) |poly| {
                spec.poly = poly.points;
                spec.poly_count = @intCast(poly.count);
            }
            const before = shadow.painted;
            shadow.sync(tree, box, &c.rediwm_clip_resolve(.{ .scale = 1 }, n(box.x), n(box.y), &spec), scale, false);
            const expected: usize = if (!case.stretched) 4 else if (more == 0) 8 else 0;
            if (shadow.painted - before != expected) std.debug.panic("shape={s} size={d}x{d} scale={d} painted={d} want={d}", .{ case.text, box.width, box.height, scale, shadow.painted - before, expected });
            assert(tree.children.prev == &client.*.node.link);
            const width: usize = @intFromFloat(@round(n(box.width + 48) * scale));
            const height: usize = @intFromFloat(@round(n(box.height + 48) * scale));
            const seen = canvas[0 .. width * height];
            @memset(seen, 0xffffffff);
            for (&shadow.views) |*v| {
                if (v.buffer == null or !v.buffer.*.node.enabled) continue;
                const b = v.buffer.*;
                assert(v.passive and v.physical_raster);
                const left = n(b.node.x + tree.node.x - box.x + 24) * scale;
                const top = n(b.node.y + tree.node.y - box.y + 16) * scale;
                const w: usize = @intCast(c.pixman_image_get_width(b.image));
                const h: usize = @intCast(c.pixman_image_get_height(b.image));
                const data = c.pixman_image_get_data(b.image);
                const wide = n(b.dst_width) * scale;
                const tall = n(b.dst_height) * scale;
                // The shown pixels whose centers this leaf covers.
                for (0..height) |py| for (0..width) |px| {
                    const u = (n(px) + 0.5 - left) / wide;
                    const u_down = (n(py) + 0.5 - top) / tall;
                    if (u < 0 or u >= 1 or u_down < 0 or u_down >= 1) continue;
                    const at = &seen[py * width + px];
                    assert(at.* == 0xffffffff); // No pixel twice.
                    at.* = data[@as(usize, @intFromFloat(u_down * n(h))) * w + @as(usize, @intFromFloat(u * n(w)))];
                };
            }
            // Only leaves on whole device pixels are sampled at the same places:
            // the corners always, whole strips only in the first two cases.
            const exact = (case.stretched or (case.width == 120 and scale != 1.25)) and @mod(n(box.width) * scale, 1) == 0 and @mod(n(box.height) * scale, 1) == 0;
            for (seen, 0..) |raw, i| {
                const x = (n(i % width) + 0.5) / scale - 24;
                const y = (n(i / width) + 0.5) / scale - 16;
                const d = if (polygon) |poly| ui.window_shape.sdPolygon(poly, x, y - 8) else c.rediwm_sd_rounded_box(x, y, 0, 8, n(box.width), n(box.height), &radii);
                const edge = if (polygon) |poly| ui.window_shape.sdPolygon(poly, x, y) else c.rediwm_sd_rounded_box(x, y, 0, 0, n(box.width), n(box.height), &radii);
                const t = std.math.clamp(1 - d / 24, 0, 1);
                const a: i64 = @intFromFloat(@round(127.5 * t * t * (3 - 2 * t) * std.math.clamp(0.5 + edge * scale, 0, 1)));
                const got: i64 = if (raw == 0xffffffff) 0 else raw >> 24;
                assert(raw == 0xffffffff or raw == @as(u32, @intCast(got)) * 0x01010000);
                // A stretched line may round the other way, by one step.
                const slack: i64 = if (!exact) 24 else if (case.stretched) 1 else 0;
                if (@abs(got - a) > slack and (exact or @abs(edge) > 2)) std.debug.panic("shape={s} size={d}x{d} scale={d} x={d} y={d} got={d} want={d}", .{ case.text, box.width, box.height, scale, x, y, got, a });
                count += 1;
            }
            const painted = shadow.painted;
            box.x += 3;
            shadow.sync(tree, box, &c.rediwm_clip_resolve(.{ .scale = 1 }, n(box.x), n(box.y), &spec), scale, false);
            assert(painted == shadow.painted);
        }
    };
    shadow.sync(tree, box, &@import("native_frame_clip.zig").resolve(box, 0), 1, true);
    for (&shadow.views) |*v| assert(v.buffer == null or (!v.buffer.*.node.enabled and v.buffer.*.image == null));
    std.debug.print("shadow: {d} pixels, stretching, reuse and disable OK\n", .{count});
}
