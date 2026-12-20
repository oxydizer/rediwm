const std = @import("std");
const tools = @import("raster_tools.zig");
const brush = @import("brush_tools.zig");
const testing = std.testing;

fn raster(width: u32, height: u32, pixels: []u32) tools.Raster {
    return .{ .width = width, .height = height, .pixels = pixels };
}

test "calligraphy sweeps a chisel nib and retracing does not stack opacity" {
    var pixels: [400]u32 = @splat(0);
    const original = pixels;
    const target = raster(20, 20, &pixels);
    try testing.expect(brush.calligraphySegment(target, &original, .{ .x = 5, .y = 4 }, .{ .x = 5, .y = 10 }, 0xffff0000, 128, 6, 0));
    try testing.expectEqual(@as(u32, 0x80800000), pixels[6 * 20 + 3]);
    try testing.expectEqual(@as(u32, 0x80800000), pixels[6 * 20 + 8]);
    try testing.expectEqual(@as(u32, 0), pixels[2 * 20 + 5]);
    const painted = pixels;
    try testing.expect(!brush.calligraphySegment(target, &original, .{ .x = 5, .y = 10 }, .{ .x = 5, .y = 4 }, 0xffff0000, 128, 6, 0));
    try testing.expectEqualSlices(u32, &painted, &pixels);
}

test "stationary calligraphic stamp follows the chosen angle and clips" {
    var pixels: [81]u32 = @splat(0);
    const original = pixels;
    const target = raster(9, 9, &pixels);
    const point = tools.Point{ .x = 0, .y = 4 };
    try testing.expect(brush.calligraphySegment(target, &original, point, point, 0xff00ff00, 255, 4, 90));
    try testing.expectEqual(@as(u32, 0xff00ff00), pixels[1 * 9 + 0]);
    try testing.expectEqual(@as(u32, 0), pixels[4 * 9 + 2]);
    try testing.expect(!brush.calligraphySegment(target, &original, .{ .x = -2147483648, .y = -2147483648 }, .{ .x = -2147483648, .y = -2147483648 }, 0xff00ff00, 255, 4, 90));
}

test "airbrush has repeatable texture from the same seed and can build opacity" {
    var first: [400]u32 = @splat(0);
    var second: [400]u32 = @splat(0);
    var first_seed: u64 = 123;
    var second_seed: u64 = 123;
    const point = tools.Point{ .x = 10, .y = 10 };
    try testing.expect(brush.airbrushDab(raster(20, 20, &first), point, 0xff0000ff, 255, 4, 100, &first_seed));
    try testing.expect(brush.airbrushDab(raster(20, 20, &second), point, 0xff0000ff, 255, 4, 100, &second_seed));
    try testing.expectEqual(first_seed, second_seed);
    try testing.expectEqualSlices(u32, &first, &second);
    try testing.expect(brush.airbrushDab(raster(20, 20, &first), point, 0xff0000ff, 255, 4, 100, &first_seed));
    var accumulated = false;
    for (first, second) |after, before| {
        try testing.expect((after >> 24) >= (before >> 24));
        try testing.expectEqual(after >> 24, after & 255);
        accumulated = accumulated or (after >> 24) > (before >> 24);
    }
    try testing.expect(accumulated);
}

test "airbrush segment clips integer-limit motion before interpolation" {
    var pixels: [100]u32 = @splat(0);
    var seed: u64 = 0;
    const target = raster(10, 10, &pixels);
    try testing.expect(brush.airbrushSegment(target, .{ .x = -2147483648, .y = 5 }, .{ .x = 2147483647, .y = 5 }, 0xffff0000, 255, 2, 100, &seed));
    try testing.expect(seed != 0);
    const saved_seed = seed;
    try testing.expect(!brush.airbrushSegment(target, .{ .x = -2147483648, .y = -1000 }, .{ .x = 2147483647, .y = -1000 }, 0xffff0000, 255, 2, 100, &seed));
    try testing.expectEqual(saved_seed, seed);
    try testing.expect(!brush.airbrushDab(target, .{ .x = 4, .y = 4 }, 0xffff0000, 255, std.math.nan(f64), 100, &seed));
    try testing.expectEqual(saved_seed, seed);
}

test "selection cut clears only the clipped selection and repeated clearing is a no-op" {
    var pixels: [6]u32 = @splat(0xffabcdef);
    const target = raster(3, 2, &pixels);
    const selected = tools.Rect{ .x = -1, .y = 1, .w = 3, .h = 10 };
    var copied = try tools.crop(testing.allocator, target, selected);
    defer copied.deinit(testing.allocator);
    try testing.expect(brush.eraseRect(target, selected));
    try testing.expectEqualSlices(u32, &.{ 0xffabcdef, 0xffabcdef, 0xffabcdef, 0, 0, 0xffabcdef }, &pixels);
    try testing.expect(!brush.eraseRect(target, selected));
    try testing.expect(tools.paste(target, copied.raster(), .{ .x = 0, .y = 1 }, 255));
    try testing.expectEqualSlices(u32, &.{ 0xffabcdef, 0xffabcdef, 0xffabcdef, 0xffabcdef, 0xffabcdef, 0xffabcdef }, &pixels);
}
