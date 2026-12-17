// Signed-distance helpers for antialiased fills, shared by the compositor's
// window chrome (chrome.zig) and the UI renderer (ui/paint.zig). No
// dependencies, so the Cairo clients can use ui/ too.
const std = @import("std");

/// Signed distance to a filled convex quad (negative inside). Vertices in
/// winding order. IQ's even-odd polygon formula unrolled for 4 sides.
pub fn sdQuad(
    px: f32,
    py: f32,
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
    cx: f32,
    cy: f32,
    dx: f32,
    dy: f32,
) f32 {
    const xs = [_]f32{ ax, bx, cx, dx };
    const ys = [_]f32{ ay, by, cy, dy };
    var distance_squared = (px - ax) * (px - ax) + (py - ay) * (py - ay);
    var sign: f32 = 1;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const j = if (i == 0) 3 else i - 1;
        const ex = xs[j] - xs[i];
        const ey = ys[j] - ys[i];
        const wx = px - xs[i];
        const wy = py - ys[i];
        const elen = ex * ex + ey * ey;
        const along = if (elen > 0) std.math.clamp((wx * ex + wy * ey) / elen, 0, 1) else 0;
        const qx = wx - ex * along;
        const qy = wy - ey * along;
        distance_squared = @min(distance_squared, qx * qx + qy * qy);
        const above_start = py >= ys[i];
        const below_end = py < ys[j];
        const left_side = ex * wy > ey * wx;
        if ((above_start and below_end and left_side) or (!above_start and !below_end and !left_side)) sign = -sign;
    }
    return sign * @sqrt(distance_squared);
}

pub inline fn sdRoundedBox(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, radius: f32) f32 {
    const corner = @min(radius, @min(w, h) / 2);
    const qx = @abs(px - (x + w / 2)) - (w / 2 - corner);
    const qy = @abs(py - (y + h / 2)) - (h / 2 - corner);
    const outside_x = @max(qx, 0);
    const outside_y = @max(qy, 0);
    return @min(@max(qx, qy), 0) + @sqrt(outside_x * outside_x + outside_y * outside_y) - corner;
}

/// Edge distance for a box with straight 45-degree cuts, as used by widget highlights.
pub inline fn sdBeveledBox(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, bevel: f32) f32 {
    const dx = @abs(px - x - w / 2);
    const dy = @abs(py - y - h / 2);
    const cut = @min(@max(0, bevel), @min(w, h) / 2);
    return @max(@max(dx - w / 2, dy - h / 2), (dx + dy - w / 2 - h / 2 + cut) / std.math.sqrt2);
}

/// Pixel coverage of a point at signed `distance` from an edge: a one-pixel
/// ramp centered on the edge.
pub inline fn coverage(distance: f32) f32 {
    return @max(0, @min(1, 0.5 - distance));
}
