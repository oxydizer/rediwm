//! Display-independent raster drawing and transforms for Paint.
//! Pixels and drawing colors use native premultiplied ARGB32. A caller owns
//! the edit transaction, history, and the raster's memory.
const std = @import("std");

pub const max_side: u32 = 4096;
pub const max_pixels: usize = 4096 * 1024;

pub const Raster = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn valid(self: Raster) bool {
        return pixelCount(self.width, self.height) == self.pixels.len;
    }

    fn index(self: Raster, point: Point) ?usize {
        if (point.x < 0 or point.y < 0 or point.x >= self.width or point.y >= self.height) return null;
        return @as(usize, @intCast(point.y)) * self.width + @as(usize, @intCast(point.x));
    }
};

pub const OwnedRaster = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn raster(self: OwnedRaster) Raster {
        return .{ .width = self.width, .height = self.height, .pixels = self.pixels };
    }

    pub fn deinit(self: *OwnedRaster, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

pub const Point = struct { x: i32, y: i32 };
pub const Rect = struct { x: i32, y: i32, w: u32, h: u32 };
/// Half-open changed interval in one document row.
pub const RowSpan = struct {
    left: usize = 0,
    right: usize = 0,
};

pub const Shape = enum { line, arrow, rect, rounded_rect, ellipse, polygon };
pub const ShapeMode = enum { stroke, fill, both };
pub const ShapeOptions = struct {
    stroke_color: u32,
    fill_color: u32,
    opacity: u8 = 255,
    stroke_width: f64 = 1,
    mode: ShapeMode = .stroke,
    dashed: bool = false,
    lock_aspect: bool = false,
    corner_radius: f64 = 8,
    polygon_sides: u8 = 5,
    star: bool = false,
};

fn pixelCount(width: u32, height: u32) ?usize {
    if (width == 0 or height == 0 or width > max_side or height > max_side) return null;
    const count = @as(usize, width) * height;
    return if (count <= max_pixels) count else null;
}

fn allocate(allocator: std.mem.Allocator, width: u32, height: u32) !OwnedRaster {
    const count = pixelCount(width, height) orelse return error.InvalidRaster;
    return .{ .width = width, .height = height, .pixels = try allocator.alloc(u32, count) };
}

fn channel(pixel: u32, shift: u5) u32 {
    return (pixel >> shift) & 255;
}

fn scaleChannel(value: u32, factor: u32) u32 {
    return (value * factor + 127) / 255;
}

/// Convert an ordinary ARGB color to the raster's premultiplied format.
pub fn premultiply(color: u32) u32 {
    const alpha = channel(color, 24);
    return (alpha << 24) |
        (scaleChannel(channel(color, 16), alpha) << 16) |
        (scaleChannel(channel(color, 8), alpha) << 8) |
        scaleChannel(channel(color, 0), alpha);
}

/// Apply tool opacity to all premultiplied channels, including alpha.
pub fn withOpacity(color: u32, opacity: u8) u32 {
    var result: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        result |= scaleChannel(channel(color, shift), opacity) << shift;
    }
    return result;
}

/// Porter-Duff source-over, without converting through straight RGB.
pub fn sourceOver(dst: u32, src: u32) u32 {
    const inverse = 255 - channel(src, 24);
    var result: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        const value: u32 = @min(255, channel(src, shift) + scaleChannel(channel(dst, shift), inverse));
        result |= value << shift;
    }
    return result;
}

fn paintPixel(pixel: *u32, color: u32) bool {
    const old = pixel.*;
    pixel.* = sourceOver(old, color);
    return old != pixel.*;
}

const Vec = struct {
    x: f64,
    y: f64,

    fn point(value: Point) Vec {
        // Integer pointer coordinates are centers of the selected pixels.
        return .{ .x = @as(f64, @floatFromInt(value.x)) + 0.5, .y = @as(f64, @floatFromInt(value.y)) + 0.5 };
    }

    fn distance(first: Vec, second: Vec) f64 {
        const dx = first.x - second.x;
        const dy = first.y - second.y;
        return @sqrt(dx * dx + dy * dy);
    }
};

const max_vertices = 128;
const Path = struct {
    vertices: [max_vertices]Vec = undefined,
    count: usize = 0,

    fn add(self: *Path, vertex: Vec) void {
        self.vertices[self.count] = vertex;
        self.count += 1;
    }
};

const Bounds = struct {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,

    fn between(first: Vec, second: Vec) Bounds {
        return .{
            .left = @min(first.x, second.x),
            .top = @min(first.y, second.y),
            .right = @max(first.x, second.x),
            .bottom = @max(first.y, second.y),
        };
    }

    fn include(self: *Bounds, point: Vec) void {
        self.left = @min(self.left, point.x);
        self.top = @min(self.top, point.y);
        self.right = @max(self.right, point.x);
        self.bottom = @max(self.bottom, point.y);
    }
};

fn constrained(from: Vec, to: Vec, shape: Shape) Vec {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    if (shape == .line or shape == .arrow) {
        const step = std.math.pi / 4.0;
        const angle = @round(std.math.atan2(dy, dx) / step) * step;
        const length = from.distance(to);
        return .{ .x = from.x + @cos(angle) * length, .y = from.y + @sin(angle) * length };
    }
    const side = @max(@abs(dx), @abs(dy));
    return .{ .x = from.x + (if (dx < 0) -side else side), .y = from.y + (if (dy < 0) -side else side) };
}

fn rectangle(path: *Path, box: Bounds) void {
    path.add(.{ .x = box.left, .y = box.top });
    path.add(.{ .x = box.right, .y = box.top });
    path.add(.{ .x = box.right, .y = box.bottom });
    path.add(.{ .x = box.left, .y = box.bottom });
}

fn roundedRectangle(path: *Path, box: Bounds, requested: f64) void {
    const radius = @min(requested, (box.right - box.left) / 2, (box.bottom - box.top) / 2);
    if (radius <= 0) return rectangle(path, box);
    const centers = [_]Vec{
        .{ .x = box.right - radius, .y = box.top + radius },
        .{ .x = box.right - radius, .y = box.bottom - radius },
        .{ .x = box.left + radius, .y = box.bottom - radius },
        .{ .x = box.left + radius, .y = box.top + radius },
    };
    const steps = 24;
    for (centers, 0..) |center, quarter| {
        const start = (@as(f64, @floatFromInt(quarter)) - 1) * std.math.pi / 2.0;
        for (0..steps + 1) |step| {
            const angle = start + @as(f64, @floatFromInt(step)) / steps * std.math.pi / 2.0;
            path.add(.{ .x = center.x + @cos(angle) * radius, .y = center.y + @sin(angle) * radius });
        }
    }
}

fn radialPath(path: *Path, box: Bounds, count: usize, star: bool) void {
    const rx = (box.right - box.left) / 2;
    const ry = (box.bottom - box.top) / 2;
    const center = Vec{ .x = box.left + rx, .y = box.top + ry };
    for (0..count) |vertex| {
        const angle = @as(f64, @floatFromInt(vertex)) / @as(f64, @floatFromInt(count)) * (2.0 * std.math.pi) - std.math.pi / 2.0;
        const factor: f64 = if (star and vertex % 2 == 1) 0.44 else 1;
        path.add(.{ .x = center.x + @cos(angle) * rx * factor, .y = center.y + @sin(angle) * ry * factor });
    }
}

const Segment = struct {
    from: Vec,
    to: Vec,
    bounds: Bounds,
    length: f64,
    phase: f64,
    solid: bool = false,

    fn init(from: Vec, to: Vec, phase: f64) Segment {
        return .{ .from = from, .to = to, .bounds = Bounds.between(from, to), .length = from.distance(to), .phase = phase };
    }

    fn crosses(self: Segment, y: f64) bool {
        return y >= self.bounds.top and y < self.bounds.bottom;
    }

    fn crossing(self: Segment, y: f64) f64 {
        return self.from.x + (y - self.from.y) * (self.to.x - self.from.x) / (self.to.y - self.from.y);
    }

    fn covers(self: Segment, point: Vec, radius: f64, dashed: bool) bool {
        // Reject a pixel outside the segment's expanded bounds first. This
        // keeps large shapes cheap even with a many-sided ellipse or polygon.
        if (point.x < self.bounds.left - radius or point.x > self.bounds.right + radius) return false;
        if (point.y < self.bounds.top - radius or point.y > self.bounds.bottom + radius) return false;
        const dx = self.to.x - self.from.x;
        const dy = self.to.y - self.from.y;
        const t = if (self.length == 0) 0 else std.math.clamp(((point.x - self.from.x) * dx + (point.y - self.from.y) * dy) / (self.length * self.length), 0, 1);
        const ex = point.x - (self.from.x + dx * t);
        const ey = point.y - (self.from.y + dy * t);
        if (ex * ex + ey * ey > radius * radius) return false;
        if (!dashed or self.solid) return true;
        const on = @max(4, radius * 5);
        const off = @max(4, radius * 3.6);
        return @mod(self.phase + self.length * t, on + off) < on;
    }
};

const Geometry = struct {
    segments: [max_vertices]Segment = undefined,
    count: usize = 0,
    bounds: Bounds,
    phase: f64 = 0,

    fn add(self: *Geometry, from: Vec, to: Vec, solid: bool) void {
        var segment = Segment.init(from, to, self.phase);
        segment.solid = solid;
        self.phase += segment.length;
        self.segments[self.count] = segment;
        self.count += 1;
        self.bounds.include(from);
        self.bounds.include(to);
    }
};

fn geometry(shape: Shape, from: Vec, to: Vec, options: ShapeOptions, stroke_width: f64) Geometry {
    var result: Geometry = .{ .bounds = Bounds.between(from, to) };
    if (shape == .line or shape == .arrow) {
        result.add(from, to, false);
        if (shape == .arrow and from.distance(to) > 0) {
            const angle = std.math.atan2(to.y - from.y, to.x - from.x);
            const head = @min(from.distance(to), @max(10, stroke_width * 3.8));
            const spread = std.math.pi / 6.5;
            for ([_]f64{ angle - spread, angle + spread }) |direction| {
                result.add(to, .{ .x = to.x - @cos(direction) * head, .y = to.y - @sin(direction) * head }, true);
            }
        }
        return result;
    }
    var path: Path = .{};
    switch (shape) {
        .line, .arrow => unreachable,
        .rect => rectangle(&path, result.bounds),
        .rounded_rect => roundedRectangle(&path, result.bounds, if (std.math.isFinite(options.corner_radius)) @max(options.corner_radius, 0) else 0),
        .ellipse => radialPath(&path, result.bounds, max_vertices, false),
        .polygon => {
            const sides: usize = std.math.clamp(options.polygon_sides, 3, 32);
            radialPath(&path, result.bounds, sides * @as(usize, if (options.star) 2 else 1), options.star);
        },
    }
    for (0..path.count) |index| {
        result.add(path.vertices[index], path.vertices[(index + 1) % path.count], false);
    }
    return result;
}

fn clippedFloor(value: f64, limit: u32) usize {
    return @intFromFloat(std.math.clamp(@floor(value), 0, @as(f64, @floatFromInt(limit))));
}

fn clippedCeil(value: f64, limit: u32) usize {
    return @intFromFloat(std.math.clamp(@ceil(value), 0, @as(f64, @floatFromInt(limit))));
}

/// Draw the committed shape once. Each pixel receives at most one fill and
/// one stroke contribution, so translucent joins cannot accumulate opacity.
pub fn drawShape(raster: Raster, shape: Shape, start: Point, end: Point, options: ShapeOptions) bool {
    return drawShapeWithDamage(raster, shape, start, end, options, null);
}

/// Report actual modified pixels, conservatively grouped into one span per row.
/// The caller must supply an empty span for every document row.
pub fn drawShapeWithDamage(raster: Raster, shape: Shape, start: Point, end: Point, options: ShapeOptions, damage: ?[]RowSpan) bool {
    return drawShapeImpl(raster, shape, start, end, options, damage, true);
}

fn drawShapeImpl(raster: Raster, shape: Shape, start: Point, end: Point, options: ShapeOptions, damage: ?[]RowSpan, comptime narrow_strokes: bool) bool {
    if (damage) |rows| std.debug.assert(rows.len == raster.height);
    if (!raster.valid() or options.opacity == 0 or !std.math.isFinite(options.stroke_width)) return false;
    const width = std.math.clamp(options.stroke_width, 1, 512);
    const radius = width / 2;
    const from = Vec.point(start);
    const to = if (options.lock_aspect) constrained(from, Vec.point(end), shape) else Vec.point(end);
    const path = geometry(shape, from, to, options, width);
    const line_only = shape == .line or shape == .arrow;
    const stroke = withOpacity(options.stroke_color, options.opacity);
    const fill = withOpacity(options.fill_color, options.opacity);
    const has_stroke = (line_only or options.mode != .fill) and channel(stroke, 24) != 0;
    const has_fill = !line_only and options.mode != .stroke and channel(fill, 24) != 0;
    if (!has_fill and !has_stroke) return false;

    const margin = if (has_stroke) radius + 1 else 0;
    const left = clippedFloor(path.bounds.left - margin, raster.width);
    const right = clippedCeil(path.bounds.right + margin, raster.width);
    const top = clippedFloor(path.bounds.top - margin, raster.height);
    const bottom = clippedCeil(path.bounds.bottom + margin, raster.height);
    if (left >= right or top >= bottom) return false;

    var changed = false;
    for (top..bottom) |y| {
        const center_y: f64 = @as(f64, @floatFromInt(y)) + 0.5;
        var crossings: [max_vertices]f64 = undefined;
        var crossing_count: usize = 0;
        var strokes: [max_vertices]usize = undefined;
        var stroke_count: usize = 0;
        for (path.segments[0..path.count], 0..) |segment, index| {
            if (has_fill and segment.crosses(center_y)) {
                // Insert crossings in ascending order. At most 128 edges.
                const crossing = segment.crossing(center_y);
                var slot = crossing_count;
                while (slot > 0 and crossings[slot - 1] > crossing) : (slot -= 1) {
                    crossings[slot] = crossings[slot - 1];
                }
                crossings[slot] = crossing;
                crossing_count += 1;
            }
            if (has_stroke and center_y >= segment.bounds.top - radius and center_y <= segment.bounds.bottom + radius) {
                strokes[stroke_count] = index;
                stroke_count += 1;
            }
        }
        if (crossing_count == 0 and stroke_count == 0) continue;
        // A thin diagonal stroke covers only a small interval of each row,
        // not its entire bounding rectangle. Intersect the segment with
        // the row's radius band and keep a conservative horizontal margin.
        var row_left = left;
        var row_right = right;
        if (narrow_strokes and line_only) {
            row_left = right;
            row_right = left;
            for (strokes[0..stroke_count]) |index| {
                const segment = path.segments[index];
                const dy = segment.to.y - segment.from.y;
                const dx = segment.to.x - segment.from.x;
                // Expand the band by a pixel too: angle snapping can produce
                // a near-horizontal segment whose rounded y lies exactly at
                // the coverage boundary.
                const band = radius + 1;
                const t0 = if (dy == 0) 0 else std.math.clamp((center_y - band - segment.from.y) / dy, 0, 1);
                const t1 = if (dy == 0) 1 else std.math.clamp((center_y + band - segment.from.y) / dy, 0, 1);
                const x0 = segment.from.x + dx * t0;
                const x1 = segment.from.x + dx * t1;
                row_left = @min(row_left, clippedFloor(@min(x0, x1) - radius - 1, raster.width));
                row_right = @max(row_right, clippedCeil(@max(x0, x1) + radius + 1, raster.width));
            }
            if (row_left >= row_right) continue;
        }
        var crossing_index: usize = 0;
        for (row_left..row_right) |x| {
            const center = Vec{ .x = @as(f64, @floatFromInt(x)) + 0.5, .y = center_y };
            while (crossing_index < crossing_count and crossings[crossing_index] <= center.x) : (crossing_index += 1) {}
            const pixel = &raster.pixels[y * raster.width + x];
            var pixel_changed = false;
            if (crossing_index % 2 != 0) pixel_changed = paintPixel(pixel, fill);
            for (strokes[0..stroke_count]) |index| {
                if (path.segments[index].covers(center, radius, options.dashed)) {
                    pixel_changed = paintPixel(pixel, stroke) or pixel_changed;
                    break;
                }
            }
            if (pixel_changed) {
                changed = true;
                if (damage) |rows| {
                    const span = &rows[y];
                    if (span.left == span.right) span.left = x;
                    span.right = x + 1;
                }
            }
        }
    }
    return changed;
}

fn straightChannel(pixel: u32, shift: u5) u32 {
    const alpha = channel(pixel, 24);
    return if (alpha == 0) 0 else @min(255, (channel(pixel, shift) * 255 + alpha / 2) / alpha);
}

fn matches(pixel: u32, reference: u32, tolerance: u8) bool {
    if (tolerance == 0) return pixel == reference;
    // Match the squared RGBA distance (root mean squared error <= tolerance)
    // rather than compare premultiplied RGB of different-alpha pixels.
    var distance: u32 = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const delta = @as(i32, @intCast(straightChannel(pixel, shift))) - @as(i32, @intCast(straightChannel(reference, shift)));
        distance += @intCast(delta * delta);
    }
    const delta = @as(i32, @intCast(channel(pixel, 24))) - @as(i32, @intCast(channel(reference, 24)));
    distance += @intCast(delta * delta);
    return distance <= 4 * @as(u32, tolerance) * tolerance;
}

/// Fill matching pixels on the active raster. Tolerance is 0..255.
pub fn floodFill(allocator: std.mem.Allocator, raster: Raster, at: Point, color: u32, opacity: u8, tolerance: u8, contiguous: bool) !bool {
    return floodFillSampled(allocator, raster, raster.pixels, at, color, opacity, tolerance, contiguous);
}

/// Sample an equally sized composite (or the target itself), and modify
/// only the target layer. A contiguous fill uses four-connected neighbors.
/// Queue slots are bounded by one per pixel and allocated before mutation.
pub fn floodFillSampled(allocator: std.mem.Allocator, raster: Raster, sample: []const u32, at: Point, color: u32, opacity: u8, tolerance: u8, contiguous: bool) !bool {
    if (!raster.valid() or sample.len != raster.pixels.len) return error.InvalidRaster;
    const start = raster.index(at) orelse return false;
    const source = withOpacity(color, opacity);
    if (channel(source, 24) == 0) return false;
    const reference = sample[start];
    var changed = false;
    if (!contiguous) {
        for (sample, raster.pixels) |value, *pixel| {
            if (matches(value, reference, tolerance)) changed = paintPixel(pixel, source) or changed;
        }
        return changed;
    }

    const count = sample.len;
    const visited = try allocator.alloc(u8, (count + 7) / 8);
    defer allocator.free(visited);
    @memset(visited, 0);
    const queue = try allocator.alloc(u32, count);
    defer allocator.free(queue);
    var tail: usize = 0;
    enqueue(queue, visited, &tail, start, sample, reference, tolerance);
    var head: usize = 0;
    const width: usize = raster.width;
    while (head < tail) : (head += 1) {
        const index: usize = queue[head];
        const x = index % width;
        changed = paintPixel(&raster.pixels[index], source) or changed;
        if (x > 0) enqueue(queue, visited, &tail, index - 1, sample, reference, tolerance);
        if (x + 1 < width) enqueue(queue, visited, &tail, index + 1, sample, reference, tolerance);
        if (index >= width) enqueue(queue, visited, &tail, index - width, sample, reference, tolerance);
        if (index + width < count) enqueue(queue, visited, &tail, index + width, sample, reference, tolerance);
    }
    return changed;
}

fn enqueue(queue: []u32, visited: []u8, tail: *usize, index: usize, sample: []const u32, reference: u32, tolerance: u8) void {
    const mask: u8 = @as(u8, 1) << @as(u3, @intCast(index % 8));
    if (visited[index / 8] & mask != 0) return;
    visited[index / 8] |= mask;
    if (!matches(sample[index], reference, tolerance)) return;
    queue[tail.*] = @intCast(index);
    tail.* += 1;
}

/// Crop the intersection of the requested rectangle and raster. A wholly
/// outside or empty selection is an error, leaving the original unchanged.
pub fn crop(allocator: std.mem.Allocator, raster: Raster, rect: Rect) !OwnedRaster {
    if (!raster.valid()) return error.InvalidRaster;
    const left: usize = @intCast(std.math.clamp(@as(i64, rect.x), 0, raster.width));
    const top: usize = @intCast(std.math.clamp(@as(i64, rect.y), 0, raster.height));
    const right: usize = @intCast(std.math.clamp(@as(i64, rect.x) + rect.w, 0, raster.width));
    const bottom: usize = @intCast(std.math.clamp(@as(i64, rect.y) + rect.h, 0, raster.height));
    if (left >= right or top >= bottom) return error.EmptySelection;
    const result = try allocate(allocator, @intCast(right - left), @intCast(bottom - top));
    const width: usize = result.width;
    for (0..result.height) |y| {
        const start = (top + y) * raster.width + left;
        @memcpy(result.pixels[y * width ..][0..width], raster.pixels[start..][0..width]);
    }
    return result;
}

/// Paste a separate source image onto the active layer, clipped to its edges.
/// The source must not alias the destination raster.
pub fn paste(raster: Raster, source: Raster, at: Point, opacity: u8) bool {
    if (!raster.valid() or !source.valid() or opacity == 0) return false;
    var changed = false;
    for (0..source.height) |y| {
        const target_y = @as(i64, at.y) + @as(i64, @intCast(y));
        if (target_y < 0 or target_y >= raster.height) continue;
        for (0..source.width) |x| {
            const target_x = @as(i64, at.x) + @as(i64, @intCast(x));
            if (target_x < 0 or target_x >= raster.width) continue;
            const dst = @as(usize, @intCast(target_y)) * raster.width + @as(usize, @intCast(target_x));
            const src = withOpacity(source.pixels[y * source.width + x], opacity);
            changed = paintPixel(&raster.pixels[dst], src) or changed;
        }
    }
    return changed;
}

fn swapPixels(first: *u32, second: *u32) bool {
    if (first.* == second.*) return false;
    std.mem.swap(u32, first, second);
    return true;
}

pub fn flipHorizontal(raster: Raster) bool {
    if (!raster.valid()) return false;
    var changed = false;
    for (0..raster.height) |y| {
        const row = raster.pixels[y * raster.width ..][0..raster.width];
        for (0..row.len / 2) |x| changed = swapPixels(&row[x], &row[row.len - 1 - x]) or changed;
    }
    return changed;
}

pub fn flipVertical(raster: Raster) bool {
    if (!raster.valid()) return false;
    var changed = false;
    for (0..raster.height / 2) |y| {
        for (0..raster.width) |x| {
            const top = y * raster.width + x;
            const bottom = (raster.height - 1 - y) * raster.width + x;
            changed = swapPixels(&raster.pixels[top], &raster.pixels[bottom]) or changed;
        }
    }
    return changed;
}

pub fn rotate90(allocator: std.mem.Allocator, raster: Raster, clockwise: bool) !OwnedRaster {
    if (!raster.valid()) return error.InvalidRaster;
    const result = try allocate(allocator, raster.height, raster.width);
    for (0..raster.height) |y| {
        for (0..raster.width) |x| {
            const target_x = if (clockwise) raster.height - 1 - y else y;
            const target_y = if (clockwise) x else raster.width - 1 - x;
            result.pixels[target_y * result.width + target_x] = raster.pixels[y * raster.width + x];
        }
    }
    return result;
}

pub const Filter = enum { invert, grayscale, warm };

/// Change straight RGB, then re-premultiply so transparent layers remain valid.
pub fn filter(raster: Raster, effect: Filter) bool {
    if (!raster.valid()) return false;
    var changed = false;
    for (raster.pixels) |*pixel| {
        const original = pixel.*;
        const alpha = channel(original, 24);
        if (alpha == 0) continue;
        const red = straightChannel(original, 16);
        const green = straightChannel(original, 8);
        const blue = straightChannel(original, 0);
        const rgb: u32 = switch (effect) {
            .invert => ((255 - red) << 16) | ((255 - green) << 8) | (255 - blue),
            .grayscale => ((299 * red + 587 * green + 114 * blue + 500) / 1000) * 0x010101,
            .warm => (@as(u32, @min(255, (red * 110 + 50) / 100 + 12)) << 16) |
                (@as(u32, @min(255, (green * 102 + 50) / 100)) << 8) |
                ((blue * 86 + 50) / 100),
        };
        pixel.* = premultiply((alpha << 24) | rgb);
        changed = changed or pixel.* != original;
    }
    return changed;
}

test {
    _ = @import("raster_tools_tests.zig");
}

test "narrow line and arrow scan matches full bounding-box scan" {
    const t = std.testing;
    var full: [64 * 48]u32 = undefined;
    var narrow: [64 * 48]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(23);
    const random = prng.random();
    for (0..400) |i| {
        // The explicit first case snaps to a near-horizontal leftward stroke
        // whose floating-point y lands on the radius boundary.
        const from: Point = if (i == 0) .{ .x = 72, .y = 27 } else .{
            .x = random.intRangeAtMost(i32, -100, 100),
            .y = random.intRangeAtMost(i32, -100, 100),
        };
        const to: Point = if (i == 0) .{ .x = -88, .y = 31 } else .{
            .x = random.intRangeAtMost(i32, -100, 100),
            .y = random.intRangeAtMost(i32, -100, 100),
        };
        const opts: ShapeOptions = .{
            .stroke_color = 0x80800000,
            .fill_color = 0,
            .opacity = 150,
            .stroke_width = if (i == 0) 18 else @floatFromInt(random.intRangeAtMost(u32, 1, 100)),
            .lock_aspect = i % 3 == 0,
            .dashed = i % 2 == 0,
        };
        const shape: Shape = if (i % 2 == 0) .line else .arrow;
        @memset(&full, 0x80102030);
        @memset(&narrow, 0x80102030);
        const expected = drawShapeImpl(.{ .width = 64, .height = 48, .pixels = &full }, shape, from, to, opts, null, false);
        const actual = drawShape(.{ .width = 64, .height = 48, .pixels = &narrow }, shape, from, to, opts);
        try t.expectEqual(expected, actual);
        try t.expectEqualSlices(u32, &full, &narrow);
    }
}
