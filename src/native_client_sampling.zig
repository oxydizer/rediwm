//! A client image keeps exact texels when its mapped source edges land on
//! the target pixel grid. For real resampling, use Classic's bilinear policy.
const std = @import("std");

pub const Edges = [4][2]f64;

// Ratios of integer sizes and fixed-point client viewport edges may carry
// floating arithmetic noise. This is far below Wayland's 1/256 source step.
const epsilon = 1e-8;

pub fn resampled(edges: Edges, width: i32, height: i32) bool {
    if (width <= 0 or height <= 0) return false;
    for (edges) |point| {
        for (point) |edge| {
            if (!std.math.isFinite(edge)) return false;
            if (@abs(edge - @round(edge)) > epsilon) return true;
        }
    }
    // Source rotation or reflection exchanges the two axes, but does not
    // change how many source pixels each target axis advances.
    const x = @abs(edges[1][0] - edges[0][0]) + @abs(edges[1][1] - edges[0][1]);
    const y = @abs(edges[2][0] - edges[0][0]) + @abs(edges[2][1] - edges[0][1]);
    return @abs(x - @as(f64, @floatFromInt(width))) > epsilon or
        @abs(y - @as(f64, @floatFromInt(height))) > epsilon;
}

fn corners(origin: [2]f64, x: [2]f64, y: [2]f64) Edges {
    return .{
        origin,
        .{ origin[0] + x[0], origin[1] + x[1] },
        .{ origin[0] + y[0], origin[1] + y[1] },
        .{ origin[0] + x[0] + y[0], origin[1] + x[1] + y[1] },
    };
}

test "fractional scale independent source and target edge rounding" {
    const t = std.testing;
    try t.expect(!resampled(corners(.{ 0, 0 }, .{ 125, 0 }, .{ 0, 50 }), 125, 50));
    try t.expect(resampled(corners(.{ 0, 0 }, .{ 126, 0 }, .{ 0, 50 }), 127, 50));
    try t.expect(resampled(corners(.{ 0, 0 }, .{ 128, 0 }, .{ 0, 50 }), 127, 50));
    try t.expect(!resampled(corners(.{ 0, 0 }, .{ 101, 0 }, .{ 0, 40 }), 101, 40));
}

test "cropped source phase, not whole image or output scale, selects sampling" {
    const t = std.testing;
    try t.expect(!resampled(corners(.{ 16, 32 }, .{ 64, 0 }, .{ 0, 32 }), 64, 32));
    try t.expect(resampled(corners(.{ 16.25, 32 }, .{ 64, 0 }, .{ 0, 32 }), 64, 32));
    try t.expect(resampled(corners(.{ 16, 32 }, .{ 64, 0 }, .{ 0, 32.0 + 1.0 / 256.0 }), 64, 32));
    try t.expect(!resampled(corners(.{ 16 + 1e-10, 32 }, .{ 64, 0 }, .{ 0, 32 }), 64, 32));
}

test "all eight rotations and mirrors preserve exact integer sampling" {
    const t = std.testing;
    for ([_]bool{ false, true }) |swap| {
        for ([_]f64{ -1, 1 }) |sx| {
            for ([_]f64{ -1, 1 }) |sy| {
                const x: [2]f64 = if (swap) .{ 0, sx * 64 } else .{ sx * 64, 0 };
                const y: [2]f64 = if (swap) .{ sy * 32, 0 } else .{ 0, sy * 32 };
                const e = corners(.{ 128, 128 }, x, y);
                try t.expect(!resampled(e, 64, 32));
                try t.expect(resampled(e, 63, 32));
                try t.expect(resampled(e, 64, 33));
            }
        }
    }
}
