//! One physical-pixel raster for the full logical shell rectangle.
//! GPU composition already honors the scene source box. Software composition
//! uses this explicit crop mapping only for a marked physical menu image.
const std = @import("std");
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;

pub const Raster = struct {
    width: i32,
    height: i32,
    scale: f32,

    pub fn forMenu(logical: Box, physical: Box) ?Raster {
        if (logical.width <= 0 or logical.height <= 0 or physical.width <= 0 or physical.height <= 0) return null;
        const sx = @as(f32, @floatFromInt(physical.width)) / @as(f32, @floatFromInt(logical.width));
        const sy = @as(f32, @floatFromInt(physical.height)) / @as(f32, @floatFromInt(logical.height));
        return .{ .width = physical.width, .height = physical.height, .scale = @min(sx, sy) };
    }

    /// A one-pixel rounding difference on a strip's short axis must not
    /// stretch or shrink the entire row of logical controls along its length.
    pub fn forPanel(logical: Box, physical: Box) ?Raster {
        var raster = forMenu(logical, physical) orelse return null;
        raster.scale = if (logical.width >= logical.height)
            @as(f32, @floatFromInt(physical.width)) / @as(f32, @floatFromInt(logical.width))
        else
            @as(f32, @floatFromInt(physical.height)) / @as(f32, @floatFromInt(logical.height));
        return raster;
    }
};

fn edge(value: i64, logical: i32, physical: i32) i32 {
    const bounded = std.math.clamp(value, 0, @as(i64, logical));
    return @intFromFloat(@round(@as(f64, @floatFromInt(bounded)) * @as(f64, @floatFromInt(physical)) / @as(f64, @floatFromInt(logical))));
}

/// The start menu source is always the whole physical image. Map the
/// existing logical clip to physical image pixels without touching other
/// compositor views or the client surface matrix path.
pub export fn shell_physical_source(clip: Box, logical_width: i32, logical_height: i32, physical_width: i32, physical_height: i32) Box {
    if (logical_width <= 0 or logical_height <= 0 or physical_width <= 0 or physical_height <= 0) return .{};
    const x = edge(clip.x, logical_width, physical_width);
    const y = edge(clip.y, logical_height, physical_height);
    const right = edge(@as(i64, clip.x) + clip.width, logical_width, physical_width);
    const bottom = edge(@as(i64, clip.y) + clip.height, logical_height, physical_height);
    return .{ .x = x, .y = y, .width = @max(0, right - x), .height = @max(0, bottom - y) };
}

/// Shared production Pixman path for the marked view. A full physical menu
/// has equal source/target dimensions, so no extra resample is performed.
pub fn blit(image: ?*c.pixman_image_t, mask: ?*c.pixman_image_t, target: ?*c.pixman_image_t, clip: Box, destination: Box, logical_width: i32, logical_height: i32) bool {
    const source = shell_physical_source(clip, logical_width, logical_height, c.pixman_image_get_width(image), c.pixman_image_get_height(image));
    return c.output_blit(image, mask, target, null, source, destination);
}

test "physical menu Pixman composition preserves every pixel and mapped clip" {
    // Link the real shared output_blit and physical-edge mapping, not a
    // replacement implementation.
    comptime {
        _ = @import("native_output_geometry.zig");
    }
    const t = std.testing;
    for ([_]i32{ 32, 40, 48 }) |width| {
        const height = @divTrunc(width * 3, 4);
        const logical: Box = .{ .width = 32, .height = 24 };
        const raster = Raster.forMenu(logical, .{ .width = width, .height = height }).?;
        try t.expectEqual(@as(f32, @floatFromInt(width)) / 32, raster.scale);
        const source = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return error.OutOfMemory;
        defer _ = c.pixman_image_unref(source);
        const target = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return error.OutOfMemory;
        defer _ = c.pixman_image_unref(target);
        const count: usize = @intCast(width * height);
        const pixels = c.pixman_image_get_data(source)[0..count];
        for (pixels, 0..) |*value, index| value.* = 0xff000000 | @as(u32, @intCast(index));
        try t.expect(blit(source, null, target, logical, .{ .width = width, .height = height }, 32, 24));
        try t.expectEqualSlices(u32, pixels, c.pixman_image_get_data(target)[0..count]);
        const crop: Box = .{ .x = 8, .y = 4, .width = 16, .height = 12 };
        const mapped = shell_physical_source(crop, 32, 24, width, height);
        @memset(c.pixman_image_get_data(target)[0..count], 0);
        try t.expect(blit(source, null, target, crop, .{ .width = mapped.width, .height = mapped.height }, 32, 24));
        const output = c.pixman_image_get_data(target)[0..count];
        for (0..@intCast(mapped.height)) |y| {
            const src: usize = @intCast((@as(i32, @intCast(y)) + mapped.y) * width + mapped.x);
            const dst = y * @as(usize, @intCast(width));
            try t.expectEqualSlices(u32, pixels[src..][0..@intCast(mapped.width)], output[dst..][0..@intCast(mapped.width)]);
            try t.expectEqual(@as(u32, 0), output[dst + @as(usize, @intCast(mapped.width))]);
        }
        try t.expectEqual(@as(u32, 0), output[@intCast(mapped.height * width)]);
    }
}

test "physical menu extent uses the real shared edges for offset and rotated heads" {
    comptime {
        _ = @import("native_output_geometry.zig");
    }
    const t = std.testing;
    const index = c.struct_output_head{ .box = .{ .x = -40, .y = 10, .width = 32, .height = 24 }, .pixels = .{ .x = 80, .width = 40, .height = 30 } };
    const logical: Box = .{ .x = -37, .y = 12, .width = 17, .height = 13 };
    const physical = c.output_pixels(&index, logical);
    try t.expectEqual(Box{ .x = 84, .y = 3, .width = 21, .height = 16 }, physical);
    const raster = Raster.forMenu(logical, physical).?;
    try t.expectEqual(@as(i32, 21), raster.width);
    try t.expectEqual(@as(i32, 16), raster.height);
    try t.expectEqual(@as(f32, 16.0 / 13.0), raster.scale);
    // Output geometry has already transposed an oriented head before the
    // scene renderer rotates its target. Use those actual physical spans.
    const rotated = c.struct_output_head{ .box = .{ .x = 20, .y = -30, .width = 24, .height = 32 }, .pixels = .{ .x = 120, .width = 30, .height = 40 } };
    const rotated_menu: Box = .{ .x = 22, .y = -27, .width = 13, .height = 17 };
    try t.expectEqual(Box{ .x = 123, .y = 4, .width = 16, .height = 21 }, c.output_pixels(&rotated, rotated_menu));
}

test "physical panel uses long-axis density despite short-axis rounding" {
    const t = std.testing;
    const horizontal = Raster.forPanel(.{ .width = 1200, .height = 37 }, .{ .width = 1500, .height = 46 }).?;
    try t.expectEqual(Raster{ .width = 1500, .height = 46, .scale = 1.25 }, horizontal);
    const vertical = Raster.forPanel(.{ .width = 37, .height = 1200 }, .{ .width = 46, .height = 1500 }).?;
    try t.expectEqual(Raster{ .width = 46, .height = 1500, .scale = 1.25 }, vertical);
    try t.expect(Raster.forPanel(.{}, .{}) == null);
}
