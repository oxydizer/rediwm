//! Backend-neutral names for compositor-owned move and resize cursors.
const std = @import("std");

pub const Shape = enum(u8) {
    grabbing,
    north,
    south,
    west,
    east,
    north_west,
    north_east,
    south_west,
    south_east,

    pub fn name(self: Shape) [:0]const u8 {
        return switch (self) {
            .grabbing => "grabbing",
            .north => "n-resize",
            .south => "s-resize",
            .west => "w-resize",
            .east => "e-resize",
            .north_west => "nw-resize",
            .north_east => "ne-resize",
            .south_west => "sw-resize",
            .south_east => "se-resize",
        };
    }
};

pub const count = std.meta.tags(Shape).len;

pub fn resize(top: bool, bottom: bool, left: bool, right: bool) ?Shape {
    if (top and left) return .north_west;
    if (top and right) return .north_east;
    if (bottom and left) return .south_west;
    if (bottom and right) return .south_east;
    if (top) return .north;
    if (bottom) return .south;
    if (left) return .west;
    if (right) return .east;
    return null;
}

/// Called by the direct cursor sampler. A private benchmark grab keeps its
/// prior default cursor; a physical interactive move owns the grabbing image.
pub fn interactive(active: bool, physical: bool, top: bool, bottom: bool, left: bool, right: bool) ?Shape {
    if (!active or !physical) return null;
    return resize(top, bottom, left, right) orelse .grabbing;
}

/// A loaded image and its dedicated identity. The image and raster storage
/// belong to the backend's preloaded cache; no allocation occurs here.
pub fn Sample(comptime Image: type, comptime Raster: type) type {
    return struct {
        image: Image,
        raster: Raster,
        revision: u64,
        shape: Shape,
    };
}

pub fn sample(shape: ?Shape, images: anytype, rasters: anytype, generation: u64) ?Sample(@TypeOf(images[0].?), @TypeOf(rasters[0])) {
    const name = shape orelse return null;
    const index = @backingInt(name);
    const image = images[index] orelse return null;
    return .{
        .image = image,
        .raster = rasters[index],
        .revision = (1 << 63) | (1 << 62) | ((generation & 0x003fffffffffffff) << 8) | @as(u64, index),
        .shape = name,
    };
}

test "compositor move and all eight resize directions use the shared cursor names" {
    const t = std.testing;
    try t.expect(interactive(false, true, false, false, false, false) == null);
    try t.expect(interactive(true, false, false, false, false, false) == null);
    try t.expectEqual(Shape.grabbing, interactive(true, true, false, false, false, false).?);
    const cases = [_]struct { bool, bool, bool, bool, []const u8 }{
        .{ true, false, false, false, "n-resize" },
        .{ false, true, false, false, "s-resize" },
        .{ false, false, true, false, "w-resize" },
        .{ false, false, false, true, "e-resize" },
        .{ true, false, true, false, "nw-resize" },
        .{ true, false, false, true, "ne-resize" },
        .{ false, true, true, false, "sw-resize" },
        .{ false, true, false, true, "se-resize" },
    };
    for (cases) |case| {
        const shared = resize(case[0], case[1], case[2], case[3]).?;
        try t.expectEqualStrings(case[4], shared.name());
        try t.expectEqual(shared, interactive(true, true, case[0], case[1], case[2], case[3]).?);
    }
}

test "grab sampling uses only a cached named raster and stable revision, with default fallback" {
    const t = std.testing;
    const Raster = struct { width: i32 = 0, height: i32 = 0, hotspot_x: i32 = 0, hotspot_y: i32 = 0 };
    var images: [count]?u32 = @splat(null);
    var rasters: [count]Raster = @splat(.{});
    images[@backingInt(Shape.grabbing)] = 7;
    rasters[@backingInt(Shape.grabbing)] = .{ .width = 24, .height = 22, .hotspot_x = 8, .hotspot_y = 9 };
    images[@backingInt(Shape.north_west)] = 8;
    rasters[@backingInt(Shape.north_west)] = .{ .width = 16, .height = 18, .hotspot_x = 1, .hotspot_y = 3 };
    // No active grab or no installed shape must leave the arrow untouched.
    try t.expect(sample(null, images, rasters, 0) == null);
    try t.expect(sample(.east, images, rasters, 0) == null);
    const grab = sample(.grabbing, images, rasters, 0).?;
    const edge = sample(.north_west, images, rasters, 0).?;
    try t.expectEqual(@as(u32, 7), grab.image);
    try t.expectEqual(@as(i32, 24), grab.raster.width);
    try t.expectEqual(@as(i32, 9), grab.raster.hotspot_y);
    try t.expectEqual(@as(u32, 8), edge.image);
    try t.expect(grab.revision != edge.revision and grab.revision != 0);
    try t.expectEqual(grab, sample(.grabbing, images, rasters, 0).?);
    try t.expect(sample(.grabbing, images, rasters, 1).?.revision != grab.revision);
}
