//! Backend-neutral shell raster geometry. No scene node, allocation, clock,
//! scheduler or input ownership belongs here. Hosts preserve their own
//! buffer lifetime and submit only when their existing dirty state requests.
const std = @import("std");
pub const Box = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

pub const Raster = struct {
    width: i32,
    height: i32,
    scale: f32,

    /// The host supplies actual allocated dimensions and the density used
    /// to shape text; do not derive logical input coordinates from pixels.
    pub fn atDensity(width: i32, height: i32, scale: f32) ?Raster {
        if (width <= 0 or height <= 0 or !std.math.isFinite(scale) or scale <= 0) return null;
        return .{ .width = width, .height = height, .scale = scale };
    }

    pub fn forMenu(logical: anytype, physical: anytype) ?Raster {
        if (logical.width <= 0 or logical.height <= 0 or physical.width <= 0 or physical.height <= 0) return null;
        const sx = @as(f32, @floatFromInt(physical.width)) / @as(f32, @floatFromInt(logical.width));
        const sy = @as(f32, @floatFromInt(physical.height)) / @as(f32, @floatFromInt(logical.height));
        return .{ .width = physical.width, .height = physical.height, .scale = @min(sx, sy) };
    }

    /// A one-pixel rounding difference on a strip's short axis must not
    /// stretch or shrink the entire row of logical controls along its length.
    pub fn forPanel(logical: anytype, physical: anytype) ?Raster {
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

/// Map a logical source clip to physical pixel edges. Both axes round edges
/// independently, so adjacent crops tile the image without gaps.
pub fn physicalSource(clip: Box, logical_width: i32, logical_height: i32, physical_width: i32, physical_height: i32) Box {
    if (logical_width <= 0 or logical_height <= 0 or physical_width <= 0 or physical_height <= 0) return .{};
    const x = edge(clip.x, logical_width, physical_width);
    const y = edge(clip.y, logical_height, physical_height);
    const right = edge(@as(i64, clip.x) + clip.width, logical_width, physical_width);
    const bottom = edge(@as(i64, clip.y) + clip.height, logical_height, physical_height);
    return .{ .x = x, .y = y, .width = @max(0, right - x), .height = @max(0, bottom - y) };
}

pub const SurfaceFrame = struct {
    raster: Raster,
    /// Widget-to-logical fit. Never fold device density into input positions.
    factor: f32,

    pub fn init(raster: Raster, factor: f32) ?SurfaceFrame {
        if (Raster.atDensity(raster.width, raster.height, raster.scale) == null or
            !std.math.isFinite(factor) or factor <= 0 or !std.math.isFinite(raster.scale * factor)) return null;
        return .{ .raster = raster, .factor = factor };
    }

    pub fn paintScale(self: SurfaceFrame) f32 {
        return self.raster.scale * self.factor;
    }

    pub fn pixelCount(self: SurfaceFrame) ?usize {
        return std.math.mul(usize, @intCast(self.raster.width), @intCast(self.raster.height)) catch null;
    }

    pub fn widgetCoordinate(logical: f32, factor: f32) f32 {
        return logical / factor;
    }
};

test "same mixer frame has logical hit coordinates at 100 125 150 200 percent" {
    const t = std.testing;
    const factor: f32 = 0.75;
    const logical = Box{ .x = -33, .y = 14, .width = 320, .height = 240 };
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |density| {
        const w: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * density));
        const h: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * density));
        const classic = SurfaceFrame.init(Raster.atDensity(w, h, density).?, factor).?;
        const clint = SurfaceFrame.init(Raster.forMenu(logical, Box{ .width = w, .height = h }).?, factor).?;
        try t.expectEqual(classic, clint);
        try t.expectEqual(density * factor, clint.paintScale());
        try t.expectEqual(@as(usize, @intCast(w * h)), clint.pixelCount().?);
        try t.expectEqual(@as(f32, 100), SurfaceFrame.widgetCoordinate(75, factor));
    }
}

test "physical edge crops tile odd extent and strip density uses long axis" {
    const t = std.testing;
    const left = physicalSource(.{ .width = 7, .height = 13 }, 17, 13, 21, 16);
    const right = physicalSource(.{ .x = 7, .width = 10, .height = 13 }, 17, 13, 21, 16);
    try t.expectEqual(left.width, right.x);
    try t.expectEqual(@as(i32, 21), right.x + right.width);
    try t.expectEqual(@as(i32, 16), right.height);
    const strip = Raster.forPanel(Box{ .width = 1200, .height = 37 }, Box{ .width = 1500, .height = 46 }).?;
    try t.expectEqual(@as(f32, 1.25), strip.scale);
    try t.expect(Raster.atDensity(0, 1, 1) == null);
    try t.expect(Raster.atDensity(1, 1, std.math.inf(f32)) == null);
    try t.expect(SurfaceFrame.init(strip, 0) == null);
}
