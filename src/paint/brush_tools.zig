//! Additional Paint brush operations over caller-owned, premultiplied raster
//! buffers. Gesture capture and undo/redo belong to the document model.
const std = @import("std");
const tools = @import("raster_tools.zig");

const Vec = struct {
    x: f64,
    y: f64,

    fn fromPoint(point: tools.Point) Vec {
        return .{ .x = @floatFromInt(point.x), .y = @floatFromInt(point.y) };
    }

    fn add(first: Vec, second: Vec) Vec {
        return .{ .x = first.x + second.x, .y = first.y + second.y };
    }

    fn sub(first: Vec, second: Vec) Vec {
        return .{ .x = first.x - second.x, .y = first.y - second.y };
    }

    fn mul(point: Vec, factor: f64) Vec {
        return .{ .x = point.x * factor, .y = point.y * factor };
    }

    fn dot(first: Vec, second: Vec) f64 {
        return first.x * second.x + first.y * second.y;
    }

    fn cross(first: Vec, second: Vec) f64 {
        return first.x * second.y - first.y * second.x;
    }
};

fn segmentDistanceSquared(point: Vec, first: Vec, last: Vec) f64 {
    const segment = last.sub(first);
    const offset = point.sub(first);
    const length = segment.dot(segment);
    const t = if (length == 0) 0 else std.math.clamp(offset.dot(segment) / length, 0, 1);
    const error_distance = point.sub(first.add(segment.mul(t)));
    return error_distance.dot(error_distance);
}

fn sweptNibCovers(point: Vec, corners: [4]Vec, tip_radius_squared: f64) bool {
    // A swept chisel nib is the convex parallelogram made by its two
    // endpoints at the start/end. Rounded tips add a small circular margin.
    // The parallelogram becomes a line when nib and drag are parallel.
    const area = corners[1].sub(corners[0]).cross(corners[3].sub(corners[0]));
    var inside = @abs(area) > 0.000001;
    for (corners, 0..) |first, index| {
        const last = corners[(index + 1) % corners.len];
        const side = last.sub(first).cross(point.sub(first));
        inside = inside and (if (area > 0) side >= 0 else side <= 0);
        if (segmentDistanceSquared(point, first, last) <= tip_radius_squared) return true;
    }
    return inside;
}

fn floorClipped(value: f64, limit: u32) usize {
    return @intFromFloat(std.math.clamp(@floor(value), 0, @as(f64, @floatFromInt(limit))));
}

fn ceilClipped(value: f64, limit: u32) usize {
    return @intFromFloat(std.math.clamp(@ceil(value), 0, @as(f64, @floatFromInt(limit))));
}

fn changedPixel(pixel: *u32, result: u32) bool {
    if (pixel.* == result) return false;
    pixel.* = result;
    return true;
}

/// Paint a continuous calligraphic segment. The gesture's immutable,
/// nonaliasing pre-edit raster supplies the blend destination. This preserves
/// one opacity application even if the pointer retraces an earlier segment.
/// A new stroke uses the previous stroke's committed pixels as its base.
pub fn calligraphySegment(
    raster: tools.Raster,
    before: []const u32,
    from: tools.Point,
    to: tools.Point,
    color: u32,
    opacity: u8,
    size: f64,
    angle_degrees: f64,
) bool {
    if (!raster.valid() or before.len != raster.pixels.len or !std.math.isFinite(size) or !std.math.isFinite(angle_degrees)) return false;
    const source = tools.withOpacity(color, opacity);
    if (source >> 24 == 0) return false;
    const diameter = std.math.clamp(size, 1, 256);
    const angle = @mod(angle_degrees, 360) * (std.math.pi / 180.0);
    const half_length = @max(2, diameter * 0.75);
    const radius = @max(0.75, diameter * 0.09);
    const nib = Vec{ .x = @cos(angle) * half_length, .y = @sin(angle) * half_length };
    const start = Vec.fromPoint(from);
    const end = Vec.fromPoint(to);
    const corners = [_]Vec{ start.sub(nib), start.add(nib), end.add(nib), end.sub(nib) };

    var left = corners[0].x;
    var right = left;
    var top = corners[0].y;
    var bottom = top;
    for (corners[1..]) |corner| {
        left = @min(left, corner.x);
        right = @max(right, corner.x);
        top = @min(top, corner.y);
        bottom = @max(bottom, corner.y);
    }
    const x0 = floorClipped(left - radius, raster.width);
    const x1 = ceilClipped(right + radius + 1, raster.width);
    const y0 = floorClipped(top - radius, raster.height);
    const y1 = ceilClipped(bottom + radius + 1, raster.height);
    if (x0 >= x1 or y0 >= y1) return false;
    var changed = false;
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const point = Vec{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
            if (!sweptNibCovers(point, corners, radius * radius)) continue;
            const index = y * raster.width + x;
            changed = changedPixel(&raster.pixels[index], tools.sourceOver(before[index], source)) or changed;
        }
    }
    return changed;
}

const Spray = struct {
    radius: f64,
    count: usize,
    source: u32,

    fn init(color: u32, opacity: u8, size: f64, density: u8) ?Spray {
        if (!std.math.isFinite(size) or opacity == 0 or density == 0) return null;
        const source = tools.withOpacity(tools.withOpacity(color, opacity), 115);
        if (source >> 24 == 0) return null;
        const radius = @max(4, std.math.clamp(size, 1, 256) * 1.15);
        const count = @max(6, (@as(usize, @min(density, 100)) * 14 + 5) / 10);
        return .{ .radius = radius, .count = count, .source = source };
    }

    fn margin(self: Spray) f64 {
        return self.radius + 2;
    }
};

/// Repeatable uniform variates. This PRNG is only for paint texture, not
/// security. Zero is mapped to one fixed nonzero initial state.
fn unit(seed: *u64) f64 {
    var state = if (seed.* == 0) @as(u64, 0x9e3779b97f4a7c15) else seed.*;
    state ^= state >> 12;
    state ^= state << 25;
    state ^= state >> 27;
    seed.* = state;
    const bits = (state *% 0x2545f4914f6cdd1d) >> 11;
    return @as(f64, @floatFromInt(bits)) / 9007199254740992.0;
}

fn sprayAt(raster: tools.Raster, center: Vec, spray: Spray, seed: *u64) bool {
    const margin = spray.margin();
    if (center.x < -margin or center.y < -margin or center.x >= @as(f64, @floatFromInt(raster.width)) + margin or center.y >= @as(f64, @floatFromInt(raster.height)) + margin) return false;
    var changed = false;
    for (0..spray.count) |_| {
        const angle = unit(seed) * (2.0 * std.math.pi);
        const radius = @sqrt(unit(seed)) * spray.radius;
        const x: i32 = @intFromFloat(@round(center.x + @cos(angle) * radius));
        const y: i32 = @intFromFloat(@round(center.y + @sin(angle) * radius));
        const diameter: i32 = if (unit(seed) < 0.35) 2 else 1;
        for (0..@as(usize, @intCast(diameter))) |dy| {
            for (0..@as(usize, @intCast(diameter))) |dx| {
                const px = x + @as(i32, @intCast(dx));
                const py = y + @as(i32, @intCast(dy));
                if (px < 0 or py < 0 or px >= raster.width or py >= raster.height) continue;
                const index = @as(usize, @intCast(py)) * raster.width + @as(usize, @intCast(px));
                const pixel = &raster.pixels[index];
                changed = changedPixel(pixel, tools.sourceOver(pixel.*, spray.source)) or changed;
            }
        }
    }
    return changed;
}

/// One airbrush deposit. Unlike the solid brush, spray intentionally
/// accumulates as the user dwells. The caller can call this on timer ticks.
pub fn airbrushDab(raster: tools.Raster, at: tools.Point, color: u32, opacity: u8, size: f64, density: u8, seed: *u64) bool {
    if (!raster.valid()) return false;
    const spray = Spray.init(color, opacity, size, density) orelse return false;
    return sprayAt(raster, Vec.fromPoint(at), spray, seed);
}

fn clipAxis(start: f64, delta: f64, low: f64, high: f64, enter: *f64, exit: *f64) bool {
    if (delta == 0) return start >= low and start <= high;
    const first = (low - start) / delta;
    const second = (high - start) / delta;
    enter.* = @max(enter.*, @min(first, second));
    exit.* = @min(exit.*, @max(first, second));
    return enter.* <= exit.*;
}

/// Interpolate spray deposits along a motion segment. The start point is
/// omitted if it was already deposited by the preceding segment. Clip the
/// segment first to the raster plus the spray radius, so even integer-limit
/// pointer coordinates cannot cause an unbounded loop.
pub fn airbrushSegment(raster: tools.Raster, from: tools.Point, to: tools.Point, color: u32, opacity: u8, size: f64, density: u8, seed: *u64) bool {
    if (!raster.valid()) return false;
    const spray = Spray.init(color, opacity, size, density) orelse return false;
    const start = Vec.fromPoint(from);
    const delta = Vec.fromPoint(to).sub(start);
    const length = @sqrt(delta.dot(delta));
    if (length == 0) return false;
    const margin = spray.margin();
    var enter: f64 = 0;
    var exit: f64 = 1;
    if (!clipAxis(start.x, delta.x, -margin, @as(f64, @floatFromInt(raster.width)) + margin, &enter, &exit) or
        !clipAxis(start.y, delta.y, -margin, @as(f64, @floatFromInt(raster.height)) + margin, &enter, &exit)) return false;
    const spacing = @max(1, std.math.clamp(size, 1, 256) * 0.3);
    const steps: usize = @intFromFloat(@ceil((exit - enter) * length / spacing));
    var changed = false;
    if (enter > 0) changed = sprayAt(raster, start.add(delta.mul(enter)), spray, seed);
    if (steps == 0) return changed;
    for (1..steps + 1) |step| {
        const t = enter + (exit - enter) * @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(steps));
        changed = sprayAt(raster, start.add(delta.mul(t)), spray, seed) or changed;
    }
    return changed;
}

/// Clear a selected rectangle on the active layer, preserving the rest.
/// A caller should use crop before this for a cut operation.
pub fn eraseRect(raster: tools.Raster, rect: tools.Rect) bool {
    if (!raster.valid()) return false;
    const left: usize = @intCast(std.math.clamp(@as(i64, rect.x), 0, raster.width));
    const top: usize = @intCast(std.math.clamp(@as(i64, rect.y), 0, raster.height));
    const right: usize = @intCast(std.math.clamp(@as(i64, rect.x) + rect.w, 0, raster.width));
    const bottom: usize = @intCast(std.math.clamp(@as(i64, rect.y) + rect.h, 0, raster.height));
    if (left >= right or top >= bottom) return false;
    var changed = false;
    for (top..bottom) |y| {
        for (raster.pixels[y * raster.width + left .. y * raster.width + right]) |*pixel| {
            changed = changedPixel(pixel, 0) or changed;
        }
    }
    return changed;
}

test {
    _ = @import("brush_tools_tests.zig");
}
