//! An elastic perimeter: fixed edges stay on the live window, while the grabbed
//! corner (or point on an edge) pulls the adjacent sides toward the target.
const std = @import("std");
const ribbon = @import("ribbon.zig");
const Polygon = @import("ui").window_shape.Resolved;
const Point = ribbon.Point;
pub const Box = struct { x: f32, y: f32, width: f32, height: f32 };
pub const Pull = struct {
    edges: @import("../resize.zig").Edges,
    // Fractional pointer position on the live window, for a single-edge drag.
    anchor: Point = .{ .x = 0.5, .y = 0.5 },
};
pub const Outline = struct {
    current: [63]Point = undefined,
    leading: [63]Point = undefined,
    len: usize = 0,

    fn append(self: *Outline, point: Point, target_point: Point, width: f32, height: f32, radius: f32, pull: Pull) void {
        const across = fraction(point.x, width, radius);
        const down = fraction(point.y, height, radius);
        const edges = pull.edges;
        const horizontal = edges.left or edges.right;
        const vertical = edges.top or edges.bottom;
        // Use the transverse coordinate for the pull, not a shared XY weight:
        // this keeps motion along an edge monotonic even during a deep shrink.
        const wx = if (!horizontal) 0 else if (vertical)
            square(if (edges.top) 1 - down else down)
        else
            bell(down, fraction(pull.anchor.y * height, height, radius));
        const wy = if (!vertical) 0 else if (horizontal)
            square(if (edges.left) 1 - across else across)
        else
            bell(across, fraction(pull.anchor.x * width, width, radius));
        const leading: Point = .{ .x = point.x + (target_point.x - point.x) * wx, .y = point.y + (target_point.y - point.y) * wy };
        if (self.len > 0 and std.meta.eql(self.current[self.len - 1], point) and std.meta.eql(self.leading[self.len - 1], leading)) return;
        std.debug.assert(self.len < self.current.len);
        self.current[self.len] = point;
        self.leading[self.len] = leading;
        self.len += 1;
    }
};

pub fn resolve(width: f32, height: f32, target: Box, radius: f32, current_polygon: ?Polygon, target_polygon: ?Polygon, pull: Pull, quality: @import("config").effects.Quality) Outline {
    var result: Outline = .{};
    if ((pull.edges.left and pull.edges.right) or (pull.edges.top and pull.edges.bottom)) return result;
    if (current_polygon) |current| {
        const goal = target_polygon orelse return result;
        if (current.count != goal.count or current.count < 3) return result;
        const budget: usize = switch (quality) {
            .low => 31,
            .balanced => 59,
            .high => 63,
        };
        const horizontal = pull.edges.left or pull.edges.right;
        const vertical = pull.edges.top or pull.edges.bottom;
        const single_edge = horizontal != vertical;
        const anchor = if (horizontal) pull.anchor.y * height else pull.anchor.x * width;
        const steps = @max(if (single_edge) @as(usize, 2) else 1, budget / current.count);
        for (0..current.count) |i| {
            const next = (i + 1) % current.count;
            const from = polyPoint(current, i);
            const to = polyPoint(current, next);
            const start = if (horizontal) from.y else from.x;
            const end = if (horizontal) to.y else to.x;
            const split = if (single_edge and start != end) (anchor - start) / (end - start) else 0;
            for (0..steps) |j| {
                // Sample the pull's peak explicitly so it moves smoothly on straight sides.
                const amount = if (split > 0 and split < 1) splitSample(j, steps, split) else ratio(j, steps);
                const mixed = mix(from, to, amount);
                var end_point = mix(polyPoint(goal, i), polyPoint(goal, next), amount);
                end_point.x += target.x;
                end_point.y += target.y;
                result.append(mixed, end_point, width, height, 0, pull);
            }
        }
    } else rounded(&result, width, height, target, radius, pull, quality);
    return result;
}

fn rounded(result: *Outline, width: f32, height: f32, target: Box, radius: f32, pull: Pull, quality: @import("config").effects.Quality) void {
    const corner_radius = std.math.clamp(radius, 0, @min(width, height) / 2);
    const target_radius = std.math.clamp(radius, 0, @min(target.width, target.height) / 2);
    const arc_steps: usize = switch (quality) {
        .low => 2,
        .balanced => 4,
        .high => 5,
    };
    const corner_grab = (pull.edges.left or pull.edges.right) and (pull.edges.top or pull.edges.bottom);
    var target_radii: [4]f32 = @splat(target_radius);
    if (corner_grab) {
        const dx = target.x + (if (pull.edges.right) target.width - width else 0);
        const dy = target.y + (if (pull.edges.bottom) target.height - height else 0);
        const strain = std.math.clamp(std.math.hypot(dx, dy) / @max(1, corner_radius * 4), 0, 1);
        const corner: usize = if (pull.edges.right) (if (pull.edges.top) @as(usize, 0) else 1) else (if (pull.edges.bottom) @as(usize, 2) else 3);
        // The pulled corner becomes a point under tension, returning to the
        // window's radius as the real size catches up.
        target_radii[corner] *= 1 - strain * strain * (3 - 2 * strain);
    }
    const curve_steps: usize = (if (quality == .low) @as(usize, 10) else 20) * (if (corner_grab) @as(usize, 1) else 2);
    const curved = [4]bool{ pull.edges.right, pull.edges.bottom, pull.edges.left, pull.edges.top };
    for (0..4) |corner| {
        for (0..arc_steps + 1) |step| {
            const angle = (@as(f32, @floatFromInt(corner)) - 1 + @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(arc_steps))) * std.math.pi / 2;
            const start = arc(width, height, corner_radius, corner, angle);
            const end_point = translated(arc(target.width, target.height, target_radii[corner], corner, angle), target);
            result.append(start, end_point, width, height, corner_radius, pull);
        }
        const angle = @as(f32, @floatFromInt(corner)) * std.math.pi / 2;
        const next = (corner + 1) % 4;
        const first = arc(width, height, corner_radius, corner, angle);
        const second = arc(width, height, corner_radius, next, angle);
        const target_first = translated(arc(target.width, target.height, target_radii[corner], corner, angle), target);
        const target_second = translated(arc(target.width, target.height, target_radii[next], next, angle), target);
        const steps: usize = if (curved[corner]) curve_steps else 1;
        for (1..steps) |step| {
            var amount = ratio(step, steps);
            if (!corner_grab) {
                // Include the exact grab point, even if it is off-centre.
                const at = switch (corner) {
                    0 => fraction(pull.anchor.y * height, height, corner_radius),
                    1 => 1 - fraction(pull.anchor.x * width, width, corner_radius),
                    2 => 1 - fraction(pull.anchor.y * height, height, corner_radius),
                    else => fraction(pull.anchor.x * width, width, corner_radius),
                };
                amount = splitSample(step, steps, at);
            }
            result.append(mix(first, second, amount), mix(target_first, target_second, amount), width, height, corner_radius, pull);
        }
    }
}

fn arc(width: f32, height: f32, radius: f32, corner: usize, angle: f32) Point {
    return .{ .x = (if (corner < 2) width - radius else radius) + @cos(angle) * radius, .y = (if (corner == 0 or corner == 3) radius else height - radius) + @sin(angle) * radius };
}

fn polyPoint(poly: Polygon, i: usize) Point {
    return .{ .x = @floatCast(poly.points[i][0]), .y = @floatCast(poly.points[i][1]) };
}

fn translated(point: Point, target: Box) Point {
    return .{ .x = point.x + target.x, .y = point.y + target.y };
}

fn mix(from: Point, to: Point, amount: f32) Point {
    return .{ .x = from.x + (to.x - from.x) * amount, .y = from.y + (to.y - from.y) * amount };
}

fn fraction(value: f32, extent: f32, radius: f32) f32 {
    return std.math.clamp((value - radius) / @max(1, extent - 2 * radius), 0, 1);
}

fn square(x: f32) f32 {
    return x * x;
}

fn ratio(numerator: usize, denominator: usize) f32 {
    return @as(f32, @floatFromInt(numerator)) / @as(f32, @floatFromInt(denominator));
}

fn splitSample(step: usize, steps: usize, at: f32) f32 {
    const midpoint = steps / 2;
    return if (step <= midpoint) at * ratio(step, midpoint) else at + (1 - at) * ratio(step - midpoint, steps - midpoint);
}

fn bell(value: f32, at: f32) f32 {
    if (value == at) return 1;
    return square(if (value < at) value / at else (1 - value) / (1 - at));
}
