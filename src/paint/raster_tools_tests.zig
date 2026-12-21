const std = @import("std");
const tools = @import("raster_tools.zig");
const testing = std.testing;

const red: u32 = 0xffff0000;
const blue: u32 = 0xff0000ff;
const green: u32 = 0xff00ff00;
const transparent: u32 = 0;
const white: u32 = 0xffffffff;

fn raster(width: u32, height: u32, pixels: []u32) tools.Raster {
    return .{ .width = width, .height = height, .pixels = pixels };
}

test "premultiplied source over and opacity preserve alpha" {
    try testing.expectEqual(@as(u32, 0x80800000), tools.premultiply(0x80ff0000));
    try testing.expectEqual(@as(u32, 0x40400000), tools.withOpacity(0x80800000, 128));
    try testing.expectEqual(@as(u32, 0xff80007f), tools.sourceOver(blue, 0x80800000));
    try testing.expectEqual(@as(u32, 0x80800000), tools.sourceOver(transparent, 0x80800000));
    try testing.expectEqual(@as(u32, 0xc0800040), tools.sourceOver(0x80000080, 0x80800000));
}

test "line follows document pixels and clips an extreme offscreen drag" {
    var pixels: [25]u32 = @splat(transparent);
    try testing.expect(tools.drawShape(raster(5, 5, &pixels), .line, .{ .x = -2147483648, .y = 2 }, .{ .x = 2147483647, .y = 2 }, .{
        .stroke_color = red,
        .fill_color = blue,
    }));
    for (pixels, 0..) |pixel, index| try testing.expectEqual(if (index / 5 == 2) red else transparent, pixel);
}

test "filled rectangle with stroke has defined interior and translucent corners do not accumulate" {
    var pixels: [81]u32 = @splat(transparent);
    try testing.expect(tools.drawShape(raster(9, 9, &pixels), .rect, .{ .x = 6, .y = 6 }, .{ .x = 2, .y = 2 }, .{
        .stroke_color = red,
        .fill_color = blue,
        .opacity = 128,
        .mode = .both,
    }));
    try testing.expectEqual(@as(u32, 0x80000080), pixels[4 * 9 + 4]);
    // Fill is applied once, stroke once at the corner. Overlapping stroke
    // segments themselves must not darken the corner another time.
    try testing.expectEqual(tools.sourceOver(0x80000080, 0x80800000), pixels[2 * 9 + 2]);
    try testing.expectEqual(@as(u32, 0x80800000), pixels[6 * 9 + 6]);
    try testing.expectEqual(transparent, pixels[0]);
}

test "rounded rectangle, ellipse and star use actual curved and concave geometry" {
    var pixels: [121]u32 = @splat(transparent);
    const target = raster(11, 11, &pixels);
    const options: tools.ShapeOptions = .{ .stroke_color = red, .fill_color = green, .mode = .fill, .corner_radius = 3, .star = true };
    for ([_]tools.Shape{ .rounded_rect, .ellipse, .polygon }) |shape| {
        @memset(&pixels, transparent);
        try testing.expect(tools.drawShape(target, shape, .{ .x = 1, .y = 1 }, .{ .x = 9, .y = 9 }, options));
        try testing.expectEqual(green, pixels[5 * 11 + 5]);
        try testing.expectEqual(transparent, pixels[1 * 11 + 1]);
        try testing.expectEqual(transparent, pixels[0]);
    }
}

test "shape modifier constrains rectangles and arrowhead stays solid with dashed shaft" {
    var pixels: [900]u32 = @splat(transparent);
    const target = raster(30, 30, &pixels);
    try testing.expect(tools.drawShape(target, .rect, .{ .x = 2, .y = 2 }, .{ .x = 12, .y = 6 }, .{
        .stroke_color = red,
        .fill_color = green,
        .mode = .fill,
        .lock_aspect = true,
    }));
    try testing.expectEqual(green, pixels[11 * 30 + 11]);
    try testing.expectEqual(transparent, pixels[12 * 30 + 12]);
    @memset(&pixels, transparent);
    try testing.expect(tools.drawShape(target, .arrow, .{ .x = 2, .y = 15 }, .{ .x = 25, .y = 15 }, .{
        .stroke_color = red,
        .fill_color = blue,
        .dashed = true,
    }));
    try testing.expectEqual(red, pixels[15 * 30 + 2]);
    try testing.expectEqual(transparent, pixels[15 * 30 + 7]);
    try testing.expectEqual(red, pixels[15 * 30 + 25]);
    try testing.expectEqual(red, pixels[12 * 30 + 19]);
}

test "contiguous fill is four-connected and paints each matching pixel once" {
    var pixels = [_]u32{
        transparent, transparent, blue, transparent,
        transparent, blue,        blue, transparent,
        blue,        transparent, blue, transparent,
    };
    const target = raster(4, 3, &pixels);
    try testing.expect(try tools.floodFill(testing.allocator, target, .{ .x = 0, .y = 0 }, red, 128, 0, true));
    try testing.expectEqualSlices(u32, &.{
        0x80800000, 0x80800000,  blue, transparent,
        0x80800000, blue,        blue, transparent,
        blue,       transparent, blue, transparent,
    }, &pixels);
    try testing.expect(try tools.floodFill(testing.allocator, target, .{ .x = 3, .y = 0 }, green, 255, 0, false));
    try testing.expectEqual(green, pixels[9]); // Disconnected matching pixel.
    try testing.expectEqual(green, pixels[11]);
    try testing.expectEqual(blue, pixels[4 + 1]);
    try testing.expect(!try tools.floodFill(testing.allocator, target, .{ .x = 40, .y = 0 }, red, 255, 0, true));
    try testing.expect(!try tools.floodFill(testing.allocator, target, .{ .x = 3, .y = 0 }, green, 255, 0, true));
}

test "sample-all-layers fill does not mutate the composite and obeys tolerance" {
    const sample = [_]u32{ 0xff101010, 0xff141414, white };
    var pixels = [_]u32{ transparent, transparent, transparent };
    const target = raster(3, 1, &pixels);
    try testing.expect(try tools.floodFillSampled(testing.allocator, target, &sample, .{ .x = 0, .y = 0 }, blue, 255, 5, true));
    try testing.expectEqualSlices(u32, &.{ blue, blue, transparent }, &pixels);
    try testing.expectEqual(@as(u32, 0xff101010), sample[0]);
    try testing.expectError(error.InvalidRaster, tools.floodFillSampled(testing.allocator, target, sample[0..1], .{ .x = 0, .y = 0 }, blue, 255, 0, true));
}

test "crop, rotation and flips use rectangular raster indexing" {
    var pixels = [_]u32{ 1, 2, 3, 4, 5, 6 };
    const target = raster(3, 2, &pixels);
    var cropped = try tools.crop(testing.allocator, target, .{ .x = -1, .y = 0, .w = 3, .h = 2 });
    defer cropped.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), cropped.width);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 4, 5 }, cropped.pixels);
    try testing.expectError(error.EmptySelection, tools.crop(testing.allocator, target, .{ .x = 8, .y = 0, .w = 1, .h = 1 }));
    var turned = try tools.rotate90(testing.allocator, target, true);
    defer turned.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), turned.width);
    try testing.expectEqual(@as(u32, 3), turned.height);
    try testing.expectEqualSlices(u32, &.{ 4, 1, 5, 2, 6, 3 }, turned.pixels);
    var restored = try tools.rotate90(testing.allocator, turned.raster(), false);
    defer restored.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &pixels, restored.pixels);
    try testing.expect(tools.flipHorizontal(target));
    try testing.expectEqualSlices(u32, &.{ 3, 2, 1, 6, 5, 4 }, &pixels);
    try testing.expect(tools.flipVertical(target));
    try testing.expectEqualSlices(u32, &.{ 6, 5, 4, 3, 2, 1 }, &pixels);
}

test "paste clips negative offsets and filters preserve alpha" {
    var pixels: [4]u32 = @splat(transparent);
    var source = [_]u32{ red, blue, white, green };
    const target = raster(2, 2, &pixels);
    try testing.expect(tools.paste(target, raster(2, 2, &source), .{ .x = -1, .y = 0 }, 128));
    try testing.expectEqualSlices(u32, &.{ 0x80000080, transparent, 0x80008000, transparent }, &pixels);
    try testing.expect(tools.filter(target, .invert));
    try testing.expectEqualSlices(u32, &.{ 0x80808000, transparent, 0x80800080, transparent }, &pixels);
    try testing.expect(tools.filter(target, .grayscale));
    try testing.expectEqual(@as(u32, 0x80000000), pixels[0] & 0xff000000);
    try testing.expect(tools.filter(target, .warm));
    try testing.expectEqual(@as(u32, 0x80000000), pixels[0] & 0xff000000);
}

test "invalid raster geometry and nonfinite stroke width cannot touch storage" {
    var pixels = [_]u32{transparent};
    const target = raster(2, 2, &pixels);
    try testing.expect(!tools.drawShape(target, .line, .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .stroke_color = red, .fill_color = red }));
    try testing.expectError(error.InvalidRaster, tools.floodFill(testing.allocator, target, .{ .x = 0, .y = 0 }, red, 255, 0, true));
    try testing.expectError(error.InvalidRaster, tools.rotate90(testing.allocator, target, true));
    try testing.expect(!tools.drawShape(raster(1, 1, &pixels), .line, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 }, .{
        .stroke_color = red,
        .fill_color = red,
        .stroke_width = std.math.inf(f64),
    }));
    try testing.expectEqual(transparent, pixels[0]);
}

test "flood fill allocation failure leaves every destination pixel unchanged" {
    for (0..2) |fail_index| {
        var pixels = [_]u32{ transparent, transparent, blue, transparent };
        const original = pixels;
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        try testing.expectError(error.OutOfMemory, tools.floodFill(failing.allocator(), raster(2, 2, &pixels), .{ .x = 0, .y = 0 }, red, 255, 0, true));
        try testing.expectEqualSlices(u32, &original, &pixels);
    }
}
