//! Backend-neutral shell raster geometry. No scene node, allocation, clock,
//! scheduler or input ownership belongs here. Hosts preserve their own
//! buffer lifetime and submit only when their existing dirty state requests.
const std = @import("std");
pub const Box = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

/// Fit an existing logical surface without changing the widget geometry.
/// Hosts supply their own available room (including any reserved taskbar
/// or tail) and retain their own placement and minimum buffer extent.
/// The caller supplies finite positive room and content extents.
pub const LogicalFit = struct {
    width: i32,
    height: i32,
    factor: f32,

    pub fn measure(available_width: f32, available_height: f32, width: f32, height: f32) LogicalFit {
        const factor = @min(1, @min(available_width / width, available_height / height));
        return .{
            .width = @intFromFloat(@round(width * factor)),
            .height = @intFromFloat(@round(height * factor)),
            .factor = factor,
        };
    }
};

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

test "calendar logical fit preserves both host extents and density independently" {
    const t = std.testing;
    // The Classic host includes a chevron on horizontal bars. Clint hosts
    // only the body. Neither host's placement or density is part of fit.
    for ([_]f32{ 1, 176, 344, 800, 1536 }) |room_w| {
        for ([_]f32{ 1, 156, 480, 960 }) |room_h| {
            for ([_]f32{ 394, 432, 484, 507, 600 }) |body| {
                for ([_]f32{ 0, 16 }) |tail| {
                    const height = body + tail;
                    // Previous host formulas, kept independently in this
                    // receipt so changes in the extracted math fail here.
                    const old_factor = @min(1, @min(room_w / 368, room_h / height));
                    const old_w: i32 = @intFromFloat(@round(368 * old_factor));
                    const old_h: i32 = @intFromFloat(@round(height * old_factor));
                    const fit = LogicalFit.measure(room_w, room_h, 368, height);
                    try t.expectEqual(LogicalFit{ .width = old_w, .height = old_h, .factor = old_factor }, fit);
                    const logical = Box{ .x = -721, .y = 37, .width = @max(1, fit.width), .height = @max(1, fit.height) };
                    const controls = @import("calendar_controls.zig");
                    for (controls.controls) |control| {
                        const rect = control.rect();
                        const sx: f64 = @as(f64, @floatFromInt(logical.x)) + @as(f64, rect.x + rect.w / 2) * old_factor;
                        const sy: f64 = @as(f64, @floatFromInt(logical.y)) + @as(f64, rect.y + rect.h / 2) * old_factor;
                        const lx = sx - @as(f64, @floatFromInt(logical.x));
                        const ly = sy - @as(f64, @floatFromInt(logical.y));
                        try t.expectEqual(controls.at(lx / old_factor, ly / old_factor), controls.at(lx / fit.factor, ly / fit.factor));
                        const old_native = controls.at(@as(f32, @floatCast(lx)) / old_factor, @as(f32, @floatCast(ly)) / old_factor);
                        try t.expectEqual(old_native, controls.at(@as(f32, @floatCast(lx)) / fit.factor, @as(f32, @floatCast(ly)) / fit.factor));
                        try t.expectEqual(@as(?controls.Control, control), old_native);
                    }
                    for ([_]f32{ 1, 1.25, 1.5, 2 }) |density| {
                        const w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * density))));
                        const h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * density))));
                        const frame = SurfaceFrame.init(Raster.atDensity(w, h, density).?, fit.factor).?;
                        try t.expectEqual(density * old_factor, frame.paintScale());
                        try t.expectEqual(@as(usize, @intCast(w * h)), frame.pixelCount().?);
                        const divider = @divTrunc(logical.width, 2);
                        const a = physicalSource(.{ .width = divider, .height = logical.height }, logical.width, logical.height, w, h);
                        const b = physicalSource(.{ .x = divider, .width = logical.width - divider, .height = logical.height }, logical.width, logical.height, w, h);
                        try t.expectEqual(a.width, b.x);
                        try t.expectEqual(w, b.x + b.width);
                        try t.expectEqual(h, b.height);
                    }
                }
            }
        }
    }
}
