//! A blurred backdrop on a real driver (llvmpipe and lavapipe will do),
//! against the same blur computed here.
const std = @import("std");
const c = @import("native_scene");
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Draw = c.struct_scene_draw;

const vulkan = @hasDecl(c, "vulkan_start");
const start = if (vulkan) c.vulkan_start else c.gles_start;
const finish = if (vulkan) c.vulkan_finish else c.gles_finish;
const frame = if (vulkan) c.vulkan_frame else c.gles_frame;

const width = 300;
const height = 200;
const menu: Box = .{ .x = 90, .y = 60, .width = 120, .height = 80 };
const radius = 12;
const saturation: f32 = 1.6;

export fn dma_start(_: *Server, _: ?*c.struct_graphics) ?*c.struct_dma_formats {
    return null;
}
export fn dma_finish(_: ?*c.struct_dma_formats) void {}
export fn dma_offer(_: ?*c.struct_dma_formats, _: u32, _: u64) bool {
    return false;
}
export fn dma_publish(_: ?*Server, _: c_int, _: c_int) bool {
    return false;
}
export fn dma_publish_sampled(_: *Server, _: c_int, _: c_int, _: ?*const anyopaque, _: usize) bool {
    return false;
}
export fn color_uniforms(_: *const c.struct_scene_view, _: [*]f32, _: f32) bool {
    return false;
}
export fn draw_intersects(draw: *const Draw, area: Box) bool {
    const at = draw.target;
    return at.x < area.x + area.width and at.x + at.width > area.x and at.y < area.y + area.height and at.y + at.height > area.y;
}
export fn full_frame(_: *const Server) Box {
    return .{ .width = width, .height = height };
}

fn data(image: *c.pixman_image_t) []u32 {
    return c.pixman_image_get_data(image)[0..@intCast(@divExact(c.pixman_image_get_stride(image), 4) * c.pixman_image_get_height(image))];
}

fn channel(pixel: u32, index: usize) f32 {
    return @floatFromInt(pixel >> @intCast(16 - 8 * index) & 255);
}

/// The blur's rows, then its columns, over what the output holds of them.
fn blurred(below: []const u32, x: usize, y: usize, sigma: f32) [3]f32 {
    var sum: [3]f32 = @splat(0);
    var total: f32 = 0;
    for (0..49) |j| for (0..49) |i| {
        const dx: i32 = @as(i32, @intCast(i)) - 24;
        const dy: i32 = @as(i32, @intCast(j)) - 24;
        const at_x: usize = @intCast(std.math.clamp(@as(i32, @intCast(x)) + dx, 0, width - 1));
        const at_y: usize = @intCast(std.math.clamp(@as(i32, @intCast(y)) + dy, 0, height - 1));
        const weight = @exp(-0.5 * @as(f32, @floatFromInt(dx * dx + dy * dy)) / (sigma * sigma));
        for (&sum, 0..) |*value, k| value.* += weight * channel(below[at_y * width + at_x], k);
        total += weight;
    };
    for (&sum) |*value| value.* /= total;
    const light = 0.213 * sum[0] + 0.715 * sum[1] + 0.072 * sum[2];
    for (&sum) |*value| value.* = std.math.clamp(light + (value.* - light) * saturation, 0, 255);
    return sum;
}

fn over(tint: u32, value: f32, index: usize) f32 {
    return channel(tint, index) + value * (1 - @as(f32, @floatFromInt(tint >> 24)) / 255);
}

const Scene = struct {
    server: Server = .{ .head_count = 1 },
    images: [2]*c.pixman_image_t = undefined,
    buffers: [2]c.struct_rediwm_buffer = @splat(.{}),
    views: [2]c.struct_scene_view = @splat(.{}),
    draws: [2]Draw = undefined,

    fn init(self: *Scene, sigma: f32) !void {
        self.* = .{};
        const server = &self.server;
        server.heads[0].pixels = .{ .width = width, .height = height };
        server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, width, height, null, 0).?;
        const boxes = [2]Box{ .{ .width = width, .height = height }, menu };
        for (&self.images, &self.buffers, &self.views, &self.draws, boxes, 0..) |*image, *buffer, *view, *draw, box, i| {
            image.* = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0).?;
            buffer.image = image.*;
            view.buffer = buffer;
            view.image_serial = i + 1;
            view.item.width = box.width;
            view.item.height = box.height;
            view.item.content.opacity = 1;
            view.item.content.src_box = .{ .width = @floatFromInt(box.width), .height = @floatFromInt(box.height) };
            draw.* = .{
                .view = view,
                .source = .{ .width = @floatFromInt(box.width), .height = @floatFromInt(box.height), .dest_width = box.width, .dest_height = box.height },
                .target = box,
            };
        }
        for (data(self.images[0]), 0..) |*pixel, i| {
            const colors = [_]u32{ 0xffe63c28, 0xff1eaa5a, 0xff2850dc, 0xfff5dc3c };
            pixel.* = colors[(i % width / 17 + i / width / 13 * 2) % 4];
        }
        @memset(data(self.images[1]), 0x9e101418); // premultiplied
        self.draws[1].backdrop = .{ .sigma = sigma, .saturation = saturation, .radius = radius };
        server.draws = .{ .data = &self.draws, .size = @sizeOf(@TypeOf(self.draws)), .alloc = @sizeOf(@TypeOf(self.draws)) };
        server.graphics = start(server) orelse return error.SkipZigTest;
        try std.testing.expect(c.gpu_backdrops(server.graphics));
    }

    fn deinit(self: *Scene) void {
        finish(self.server.graphics);
        for (self.images) |image| _ = c.pixman_image_unref(image);
        _ = c.pixman_image_unref(self.server.output);
    }

    fn render(self: *Scene, area: Box) ![]u32 {
        self.server.damage = area;
        try std.testing.expect(frame(&self.server));
        return data(self.server.output.?);
    }
};

/// Far enough from the corners that the rounded box covers it whole.
fn inside(x: usize, y: usize) bool {
    const dx = @min(x -% @as(usize, menu.x), @as(usize, menu.x + menu.width - 1) -% x);
    const dy = @min(y -% @as(usize, menu.y), @as(usize, menu.y + menu.height - 1) -% y);
    return dx < menu.width and dy < menu.height and dx > 0 and dy > 0 and (dx >= radius or dy >= radius);
}

test "what is below shows through blurred, only inside the box, for any sigma" {
    for ([_]f32{ 2.5, 9, 24, 48 }) |sigma| {
        var scene: Scene = undefined;
        try scene.init(sigma);
        defer scene.deinit();
        const pixels = try scene.render(full_frame(&scene.server));
        const below = data(scene.images[0]);
        var worst: f32 = 0;
        for (pixels, 0..) |pixel, i| {
            const x = i % width;
            const y = i / width;
            const within = x >= menu.x and x < menu.x + menu.width and y >= menu.y and y < menu.y + menu.height;
            if (!within) try std.testing.expectEqual(below[i] & 0xffffff, pixel & 0xffffff);
            if (!inside(x, y)) continue;
            const wanted = blurred(below, x, y, sigma);
            for (wanted, 0..) |value, k| worst = @max(worst, @abs(over(0x9e101418, value, k) - channel(pixel, k)));
        }
        std.debug.print("sigma {d}: largest difference {d:.2}\n", .{ sigma, worst });
        try std.testing.expect(worst <= 2);
        // The corner is cut out of the blur, so the menu's own picture lies
        // over the sharp one there.
        const corner = menu.y * width + menu.x;
        for (0..3) |k| try std.testing.expectApproxEqAbs(over(0x9e101418, channel(below[corner], k), k), channel(pixels[corner], k), 1.5);
    }
}

test "a small change below a blur leaves the same picture as a whole new frame" {
    var scene: Scene = undefined;
    try scene.init(24);
    defer scene.deinit();
    _ = try scene.render(full_frame(&scene.server));
    // One changed spot within reach of the menu, and one inside it.
    for ([_][2]usize{ .{ 70, 90 }, .{ 150, 100 } }, 0..) |at, round| {
        for (0..6) |row| @memset(data(scene.images[0])[(at[1] + row) * width + at[0] ..][0..6], 0xffffffff);
        scene.views[0].image_serial = 10 + round;
        const part = try std.testing.allocator.dupe(u32, try scene.render(.{ .x = @intCast(at[0]), .y = @intCast(at[1]), .width = 6, .height = 6 }));
        defer std.testing.allocator.free(part);
        try std.testing.expectEqualSlices(u32, try scene.render(full_frame(&scene.server)), part);
    }
}

test "a blur at the output's edge repeats the edge" {
    var scene: Scene = undefined;
    try scene.init(24);
    defer scene.deinit();
    scene.draws[1].target = .{ .x = 0, .y = 0, .width = menu.width, .height = menu.height };
    const pixels = try scene.render(full_frame(&scene.server));
    for ([_][2]usize{ .{ 1, 40 }, .{ 60, 1 }, .{ 20, 20 } }) |at| {
        const wanted = blurred(data(scene.images[0]), at[0], at[1], 24);
        for (wanted, 0..) |value, k| try std.testing.expectApproxEqAbs(over(0x9e101418, value, k), channel(pixels[at[1] * width + at[0]], k), 2);
    }
}
