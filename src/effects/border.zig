//! Outward glow following the frame outline, using the optional ribbon pass.
const std = @import("std");
const ribbon = @import("ribbon.zig");
const shape = @import("ui").window_shape;

pub fn glowReach(preset: ribbon.Preset, scale: f32) f32 {
    return std.math.clamp(preset.width_px * 0.4, 6, 24) / scale;
}

pub fn mesh(width: f32, height: f32, radius: f32, polygon: ?shape.Resolved, reach: f32, strength: f32, preset: ribbon.Preset) ribbon.Geometry {
    var result: ribbon.Geometry = .{};
    if (width <= 0 or height <= 0 or reach <= 0 or strength <= 0) return result;
    result.mesh.edge = 1;
    result.mesh.setColors(preset);
    if (polygon) |poly| {
        var area: f64 = 0;
        for (poly.points[0..poly.count], 0..) |point, i| {
            const next = poly.points[(i + 1) % poly.count];
            area += point[0] * next[1] - next[0] * point[1];
        }
        const winding: f32 = if (area >= 0) 1 else -1;
        for (poly.points[0..poly.count], 0..) |point, i| {
            const prev = poly.points[(i + poly.count - 1) % poly.count];
            const next = poly.points[(i + 1) % poly.count];
            const incoming = normal(point[0] - prev[0], point[1] - prev[1], winding);
            const outgoing = normal(next[0] - point[0], next[1] - point[1], winding);
            // Bound miters at acute corners so glow and damage stay local.
            const divisor = @max(0.5, 1 + incoming[0] * outgoing[0] + incoming[1] * outgoing[1]);
            pair(&result, @floatCast(point[0]), @floatCast(point[1]), (incoming[0] + outgoing[0]) / divisor, (incoming[1] + outgoing[1]) / divisor, reach, strength);
        }
    } else {
        const bounded = std.math.clamp(radius, 0, @min(width, height) / 2);
        const centers = [4][2]f32{ .{ width - bounded, bounded }, .{ width - bounded, height - bounded }, .{ bounded, height - bounded }, .{ bounded, bounded } };
        for (centers, 0..) |center, corner| {
            for (0..9) |step| {
                const angle = (@as(f32, @floatFromInt(corner)) - 1 + @as(f32, @floatFromInt(step)) / 8) * (std.math.pi / 2.0);
                const nx = @cos(angle);
                const ny = @sin(angle);
                pair(&result, center[0] + nx * bounded, center[1] + ny * bounded, nx, ny, reach, strength);
            }
        }
    }
    // Close the strip with exactly the first pair, avoiding a seam at the join.
    result.mesh.vertices[result.mesh.count] = result.mesh.vertices[0];
    result.mesh.vertices[result.mesh.count + 1] = result.mesh.vertices[1];
    result.mesh.count += 2;
    result.enclose();
    return result;
}

fn normal(dx: f64, dy: f64, winding: f32) [2]f32 {
    const length = @max(0.001, std.math.hypot(dx, dy));
    return .{ @as(f32, @floatCast(dy / length)) * winding, -@as(f32, @floatCast(dx / length)) * winding };
}

/// A glow centered on the fill's outer perimeter, with a small inward overlap.
/// Unlike a window frame this edge has no solid ring underneath its glow.
pub fn path(source: []const ribbon.Point, reach: f32, strength: f32, preset: ribbon.Preset) ribbon.Geometry {
    var result: ribbon.Geometry = .{};
    if (source.len < 3 or source.len > 63 or reach <= 0 or strength <= 0) return result;
    var unique: [63]ribbon.Point = undefined;
    var len: usize = 0;
    for (source) |point| {
        if (len > 0 and near(unique[len - 1], point)) continue;
        unique[len] = point;
        len += 1;
    }
    if (len > 1 and near(unique[0], unique[len - 1])) len -= 1;
    if (len < 3) return result;
    const points = unique[0..len];
    result.mesh.edge = 1;
    result.mesh.setColors(preset);
    var area: f64 = 0;
    for (points, 0..) |point, i| {
        const next = points[(i + 1) % points.len];
        area += @as(f64, point.x) * next.y - @as(f64, next.x) * point.y;
    }
    const winding: f32 = if (area >= 0) 1 else -1;
    for (points, 0..) |point, i| {
        const prev = points[(i + points.len - 1) % points.len];
        const next = points[(i + 1) % points.len];
        const incoming = normal(point.x - prev.x, point.y - prev.y, winding);
        const outgoing = normal(next.x - point.x, next.y - point.y, winding);
        const divisor = @max(0.5, 1 + incoming[0] * outgoing[0] + incoming[1] * outgoing[1]);
        const nx = (incoming[0] + outgoing[0]) / divisor;
        const ny = (incoming[1] + outgoing[1]) / divisor;
        const inward = @min(3, reach * 0.15);
        const at = result.mesh.count;
        result.mesh.vertices[at] = .{ point.x - nx * inward, point.y - ny * inward, -inward / reach, strength };
        result.mesh.vertices[at + 1] = .{ point.x + nx * reach, point.y + ny * reach, 1, strength };
        result.mesh.count += 2;
    }
    result.mesh.vertices[result.mesh.count] = result.mesh.vertices[0];
    result.mesh.vertices[result.mesh.count + 1] = result.mesh.vertices[1];
    result.mesh.count += 2;
    result.enclose();
    return result;
}

fn near(first: ribbon.Point, second: ribbon.Point) bool {
    return @abs(first.x - second.x) < 0.001 and @abs(first.y - second.y) < 0.001;
}

fn pair(result: *ribbon.Geometry, x: f32, y: f32, nx: f32, ny: f32, reach: f32, strength: f32) void {
    const i = result.mesh.count;
    result.mesh.vertices[i] = .{ x, y, 0, strength };
    result.mesh.vertices[i + 1] = .{ x + nx * reach, y + ny * reach, 1, strength };
    result.mesh.count += 2;
}

test {
    _ = @import("border_tests.zig");
}
