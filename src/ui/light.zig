//! Where hand-shaded pixels take their light from.
//!
//! Neumorphic relief (`relief.zig`) is lit from `relief_light_angle`. The
//! lighting painters draw themselves (button edge strips, shaded toggles and
//! sliders, the window drop shadow) were designed for that light at its
//! default 135° (upper left), with their own highlights straight above and
//! shadows straight below. `Rig` turns all of them together by
//! `relief_light_angle - 135`, so the two kinds of shading keep their designed
//! relationship as the light moves, and at 135° every result is bit for bit
//! what it was before the light could move: the rotation is then exactly the
//! identity (`c = 1`, `s = 0`), and the helpers reduce to the expressions the
//! painters used.
//!
//! Coordinates are y down. "Designed" means the frame the painters were
//! written in, where the light is straight up.
const std = @import("std");

pub const default_angle: f32 = 135;

pub const Rig = struct {
    c: f32 = 1,
    s: f32 = 0,

    /// The rig for a light at `angle_degrees` (counter-clockwise from +x, as
    /// `relief_light_angle`). Quarter turns are exact.
    pub fn of(angle_degrees: f32) Rig {
        const turn = if (std.math.isFinite(angle_degrees)) @mod(angle_degrees - default_angle, 360) else 0;
        if (turn == 0) return .{};
        const radians = turn * (std.math.pi / 180.0);
        var rig: Rig = .{ .c = @cos(radians), .s = @sin(radians) };
        const epsilon = 1e-6;
        if (@abs(rig.s) < epsilon) rig = .{ .c = std.math.sign(rig.c), .s = 0 };
        if (@abs(rig.c) < epsilon) rig = .{ .c = 0, .s = std.math.sign(rig.s) };
        return rig;
    }

    pub fn isDefault(rig: Rig) bool {
        return rig.c == 1 and rig.s == 0;
    }

    /// A vector designed for the default light (a shadow's drop, a highlight's
    /// nudge), turned to follow the actual light.
    pub fn offset(rig: Rig, x: f32, y: f32) [2]f32 {
        return .{ x * rig.c + y * rig.s, y * rig.c - x * rig.s };
    }

    /// A point or normal in the designed frame: the inverse of `offset`.
    pub fn local(rig: Rig, x: f32, y: f32) [2]f32 {
        return .{ x * rig.c - y * rig.s, y * rig.c + x * rig.s };
    }

    /// How far (`x`, `y`), relative to a `w` x `h` box's top-left, lies along
    /// the light's fall: 0 at the box's most lit point, 1 at its darkest, not
    /// clamped. At the default light this is `y / h`.
    pub fn fall(rig: Rig, x: f32, y: f32, w: f32, h: f32) f32 {
        const along = y * rig.c + x * rig.s;
        const start = @min(0, h * rig.c) + @min(0, w * rig.s);
        const extent = @abs(h * rig.c) + @abs(w * rig.s);
        return (along - start) / extent;
    }

    /// How much an edge with outward normal (`nx`, `ny`) faces the light,
    /// -1 to 1: the top edge is 1 at the default light, the bottom -1, the
    /// sides 0.
    pub fn facing(rig: Rig, nx: f32, ny: f32) f32 {
        const toward = rig.offset(0, -1);
        return nx * toward[0] + ny * toward[1];
    }
};

test "the default light is the identity" {
    const rig = Rig.of(135);
    try std.testing.expect(rig.isDefault());
    try std.testing.expect(Rig.of(495).isDefault());
    try std.testing.expect(Rig.of(-225).isDefault());
    try std.testing.expect(Rig.of(std.math.nan(f32)).isDefault());
    for ([_]f32{ -3.5, 0, 0.1, 7.25, 41 }) |x| for ([_]f32{ -0.5, 0, 0.3, 11.7, 30 }) |y| {
        try std.testing.expectEqual([2]f32{ x, y }, rig.offset(x, y));
        try std.testing.expectEqual([2]f32{ x, y }, rig.local(x, y));
        // Bit-identical to the painters' old `y / h`.
        try std.testing.expectEqual(y / 13.3, rig.fall(x, y, 41.7, 13.3));
    };
    try std.testing.expectEqual(@as(f32, 1), rig.facing(0, -1));
    try std.testing.expectEqual(@as(f32, -1), rig.facing(0, 1));
    try std.testing.expectEqual(@as(f32, 0), rig.facing(-1, 0));
    try std.testing.expectEqual(@as(f32, 0), rig.facing(1, 0));
}

test "quarter turns are exact and the light moves with the angle" {
    // Light from the lower left (225): the designed "up" is now the left.
    const left = Rig.of(225);
    try std.testing.expectEqual(Rig{ .c = 0, .s = 1 }, left);
    try std.testing.expectEqual([2]f32{ 8, 0 }, left.offset(0, 8)); // shadow falls right
    try std.testing.expectEqual(@as(f32, 1), left.facing(-1, 0));
    try std.testing.expectEqual(@as(f32, 0.25), left.fall(10, 3, 40, 12));
    // Opposite light (315, lower right): everything flips.
    const flipped = Rig.of(315);
    try std.testing.expectEqual(Rig{ .c = -1, .s = 0 }, flipped);
    try std.testing.expectEqual([2]f32{ 0, -8 }, flipped.offset(0, 8));
    try std.testing.expectEqual(@as(f32, 1), flipped.facing(0, 1));
    try std.testing.expectEqual(@as(f32, 0.75), flipped.fall(0, 3, 40, 12));
}

test "local undoes offset and fall stays within the box" {
    const rig = Rig.of(200);
    const moved = rig.offset(3, -4);
    const back = rig.local(moved[0], moved[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 3), back[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -4), back[1], 1e-5);
    for ([_][2]f32{ .{ 0, 0 }, .{ 30, 0 }, .{ 0, 10 }, .{ 30, 10 }, .{ 15, 5 } }) |point| {
        const t = rig.fall(point[0], point[1], 30, 10);
        try std.testing.expect(t >= -1e-5 and t <= 1 + 1e-5);
    }
}
