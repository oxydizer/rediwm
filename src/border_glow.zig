//! Where the pointer is relative to a window's edge, for the highlight the frame
//! shows near it (`Toplevel.setGlow`). Pure geometry, in frame units.
const std = @import("std");

pub const Probe = struct {
    /// 0 at `reach` from the edge or beyond, 1 on it, eased.
    near: f32,
    /// The point of the edge closest to the pointer.
    x: f32,
    y: f32,
};

/// The frame is `width` by `height` at the origin with corner `radius`. Null when
/// the pointer is `reach` or more from the edge, on either side of it.
pub fn probe(width: f32, height: f32, radius: f32, px: f32, py: f32, reach: f32) ?Probe {
    if (!(reach > 0) or !(width > 0) or !(height > 0)) return null;
    const corner = @min(radius, 0.5 * @min(width, height));
    const qx = @abs(px - 0.5 * width) - (0.5 * width - corner);
    const qy = @abs(py - 0.5 * height) - (0.5 * height - corner);
    const outside = std.math.hypot(@max(qx, 0), @max(qy, 0));
    const distance = @abs(outside + @min(@max(qx, qy), 0) - corner);
    if (!(distance < reach)) return null;

    var ex: f32 = undefined;
    var ey: f32 = undefined;
    if (px < 0 or px > width or py < 0 or py > height) {
        ex = std.math.clamp(px, 0, width);
        ey = std.math.clamp(py, 0, height);
    } else {
        // Inside: the nearest side.
        const to_left = px;
        const to_right = width - px;
        const to_top = py;
        const to_bottom = height - py;
        const nearest = @min(@min(to_left, to_right), @min(to_top, to_bottom));
        ex = px;
        ey = py;
        if (nearest == to_left) ex = 0 else if (nearest == to_right) ex = width else if (nearest == to_top) ey = 0 else ey = height;
    }
    const falloff = 1 - distance / reach;
    return .{ .near = falloff * falloff * (3 - 2 * falloff), .x = ex, .y = ey };
}

/// Same retained sample quantization as Classic's setGlow.
pub fn quantized(value: ?Probe) ?Probe {
    const p = value orelse return null;
    const near = @round(p.near * 64) / 64;
    if (near <= 0) return null;
    return .{ .near = near, .x = @round(p.x), .y = @round(p.y) };
}

/// CPU equivalent of the radial/depth falloff in shaped.frag.glsl. The
/// native rim owns only its own pixels; it never paints into client content.
pub const Light = struct {
    reach: f32 = 0,
    radius: f32 = 0,
    depth: f32 = 0,
    color: [4]f32 = @splat(0),

    pub fn coverage(self: Light, p: Probe, x: f32, y: f32, inward: f32, border: f32) f32 {
        if (!(self.radius > 0)) return 0;
        const dx = x - p.x;
        const dy = y - p.y;
        const squared = dx * dx + dy * dy;
        if (squared >= self.radius * self.radius) return 0;
        const g = ease(1 - @sqrt(squared) / self.radius);
        // The shader's border coverage for a one-device-pixel AA ramp.
        const t = if (self.depth > 0)
            1 - ease(std.math.clamp((inward - border) / self.depth, 0, 1))
        else
            std.math.clamp(border - inward + 0.5, 0, 1);
        return p.near * g * t;
    }
};

fn ease(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

test "edge light decays along the rim and inward after the border" {
    const light: Light = .{ .reach = 56, .radius = 36, .depth = 3 };
    const p = quantized(probe(100, 60, 0, 30, 0, light.reach)).?;
    try std.testing.expectEqual(@as(f32, 1), light.coverage(p, 30, 0, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), light.coverage(p, 48, 0, 0, 1), 0.001);
    try std.testing.expectEqual(@as(f32, 0), light.coverage(p, 66, 0, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), light.coverage(p, 30, 0, 2.5, 1), 0.001);
    try std.testing.expectEqual(@as(f32, 0), light.coverage(p, 30, 0, 4, 1));
    try std.testing.expectEqual(p, quantized(probe(100, 60, 0, 30.1, 0, light.reach)).?);
}
