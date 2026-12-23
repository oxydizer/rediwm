const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");

test "physical anchors survive disconnection, ties prefer first head and work area follows root" {
    var server: c.struct_server = .{};
    var root: c.struct_surface = .{ .server = &server };
    var child: c.struct_surface = .{ .server = &server, .root = &root };
    root.visual.primary = 1;
    try expect(c.output_intersections(&server, &root.visual) == 0 and root.visual.primary == 1);
    server.head_count = 2;
    server.heads[0].box = .{ .x = -100, .width = 100, .height = 80 };
    server.heads[1].box = .{ .width = 100, .height = 80 };
    server.heads[1].index = 1;
    server.work_area = .{ .x = -100, .y = 5, .width = 100, .height = 75 };
    root.visual.box = .{ .x = -10, .width = 20, .height = 10 };
    try expect(c.output_intersections(&server, &root.visual) == 3 and root.visual.primary == 0);
    try expect(c.output_area(&child, false).y == 5);
    server.heads[0].usable = .{ .y = 12, .width = 100, .height = 68 };
    try expect(c.output_area(&child, false).y == 12);
    root.fullscreen_head = &server.heads[1];
    try expect(c.output_area(&child, true).x == 0);
    root.visual.box.x = -9;
    try expect(c.output_intersections(&server, &root.visual) == 3 and root.visual.primary == 1);
    root.visual.box.x = 100;
    try expect(c.output_intersections(&server, &root.visual) == 0 and root.visual.primary == 0);
}

test "fractional adjacent rectangles share an edge and pointer clamping keeps subpixels" {
    var server: c.struct_server = .{ .head_count = 2 };
    const head = &server.heads[0];
    head.box = .{ .x = -100, .width = 100, .height = 80 };
    head.pixels = .{ .x = 300, .width = 125, .height = 120 };
    server.heads[1].box = .{ .x = 10, .width = 80, .height = 80 };
    for (1..100) |i| {
        const cut: i32 = @intCast(i);
        const left = c.output_pixels(head, .{ .x = -100, .width = cut, .height = 80 });
        const right = c.output_pixels(head, .{ .x = cut - 100, .width = 100 - cut, .height = 80 });
        try expect(left.x == 300 and left.x + left.width == right.x and right.x + right.width == 425 and right.height == 120);
    }
    var x: f64 = 4.5;
    var y: f64 = 17.25;
    try expect(!c.output_contains(&server, x, y));
    c.output_clamp(&server, &x, &y);
    try expect(x == -1 and y == 17.25);
    x = 9.5;
    c.output_clamp(&server, &x, &y);
    try expect(x == 10 and y == 17.25);
    x = 89.75;
    c.output_clamp(&server, &x, &y);
    try expect(x == 89.75);
    server.head_count = 0;
    c.output_clamp(&server, &x, &y);
    try expect(x == 89.75 and y == 17.25);
}

test "scaled Pixman crop restores source transform for the next unscaled copy" {
    var pixels = [_]u32{ 0xffff0000, 0xff00ff00, 0xff0000ff };
    var result: [6]u32 = @splat(0);
    const src = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 3, 1, &pixels, 12).?;
    defer _ = c.pixman_image_unref(src);
    const dst = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 6, 1, &result, 24).?;
    defer _ = c.pixman_image_unref(dst);
    var base: c.pixman_transform_t = undefined;
    c.pixman_transform_init_identity(&base);
    try expect(c.output_blit(src, null, dst, &base, .{ .x = 1, .width = 2, .height = 1 }, .{ .width = 4, .height = 1 }));
    try expect(c.output_blit(src, null, dst, &base, .{ .width = 2, .height = 1 }, .{ .x = 4, .width = 2, .height = 1 }));
    try std.testing.expectEqualSlices(u32, &.{ pixels[1], pixels[1], pixels[2], pixels[2], pixels[0], pixels[1] }, &result);
    try expect(c.output_blit(null, null, null, null, .{}, .{}));
}
