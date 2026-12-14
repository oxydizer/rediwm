//! Position on the field's rounded border, at constant speed through its
//! straight sides and corners. Focus and frame scheduling belong to the host.
const std = @import("std");

pub const Point = struct { x: f32, y: f32 };

pub fn point(w: f32, h: f32, radius: f32, phase: f32) Point {
    const r = std.math.clamp(radius, 0, @min(w, h) / 2);
    const horizontal = w - 2 * r;
    const vertical = h - 2 * r;
    const arc = r * (std.math.pi / 2.0);
    const half = horizontal + vertical + 2 * arc;
    const loop = @mod(phase, 1);
    const mirror = loop >= 0.5;
    var along = loop * (2 * half) - (if (mirror) half else 0);
    const first: Point = first: {
        if (along <= horizontal) break :first .{ .x = r + along, .y = 0 };
        along -= horizontal;
        if (along < arc) {
            const angle = along / r;
            break :first .{ .x = w - r + r * @sin(angle), .y = r - r * @cos(angle) };
        }
        along -= arc;
        if (along <= vertical or r == 0) break :first .{ .x = w, .y = r + along };
        const angle = (along - vertical) / r;
        break :first .{ .x = w - r + r * @cos(angle), .y = h - r + r * @sin(angle) };
    };
    return if (mirror) .{ .x = w - first.x, .y = h - first.y } else first;
}

test "field outline completes a continuous loop inside the border" {
    const expect = std.testing.expect;
    try std.testing.expectEqual(Point{ .x = 8, .y = 0 }, point(200, 36, 8, 0));
    try std.testing.expectEqual(point(200, 36, 8, 0), point(200, 36, 8, 1));
    try std.testing.expectEqual(Point{ .x = 192, .y = 36 }, point(200, 36, 8, 0.5));
    const before_seam = point(200, 36, 8, 0.9999);
    try expect(@abs(before_seam.x - 8) < 0.1 and before_seam.y < 0.1);
    for ([_]f32{ 0, 8, 18, 40 }) |radius| {
        for (0..256) |i| {
            const p = point(200, 36, radius, @as(f32, @floatFromInt(i)) / 256);
            try expect(p.x >= 0 and p.x <= 200 and p.y >= 0 and p.y <= 36);
        }
    }
}
