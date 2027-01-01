//! A window's outline as a polygon, written in a theme as
//! `window_shape = "0 12, 18 0, -40 0, ..."`: up to sixteen points, each an
//! `x y` pair, separated by commas. A coordinate is
//!
//!   * `12`   logical px from the left (x) or top (y) edge,
//!   * `-12`  logical px from the right or bottom edge (`-0` is the edge itself),
//!   * `40%`  a fraction of the width or height (`-40%` from the far side).
//!
//! so one outline fits a window of any size, and a notch keeps its depth. Pure
//! arithmetic, no compositor: the points are resolved against the live frame by
//! `resolve` and handed to the projection (`projection.ClipSpec.poly`), whose
//! shader and C code use the same distance function as `sdPolygon`.
const std = @import("std");

pub const max_points = 16;

pub const Error = error{InvalidShape};

const Anchor = struct {
    value: f32,
    percent: bool,
    far: bool,

    fn resolve(anchor: Anchor, length: f64, density: f64) f64 {
        const along: f64 = if (anchor.percent) @as(f64, anchor.value) / 100.0 * length else @as(f64, anchor.value) * density;
        return std.math.clamp(if (anchor.far) length - along else along, 0, length);
    }
};

pub const Outline = struct {
    count: usize = 0,
    points: [max_points][2]Anchor = undefined,
};

pub const Resolved = struct {
    count: usize = 0,
    points: [max_points][2]f64 = @splat(.{ 0, 0 }),
};

/// The desktop shape policy is independent of the compositor's placement
/// representation. Floating, half-tiled, quarter-tiled and automatic layout
/// frames are all windowed. Maximized frames use the configured radius;
/// true fullscreen is always square. Polygon outlines remain windowed only.
pub const FrameState = enum {
    windowed,
    maximized,
    fullscreen,

    pub fn fromFlags(maximized: bool, fullscreen: bool) FrameState {
        return if (fullscreen) .fullscreen else if (maximized) .maximized else .windowed;
    }

    pub fn cornerRadius(self: FrameState, configured: f32, density: f32) f32 {
        return if (self != .fullscreen) configured * density else 0;
    }
};

/// Classic's parsed outline and last resolved frame. A presenter supplies
/// its real polygon capability; unsupported renderers must use the ordinary
/// rounded rectangle instead of reporting a shape that they cannot paint.
/// This cache is owned by the calling compositor's event loop.
pub const FrameOutlineCache = struct {
    text: [256]u8 = undefined,
    len: usize = 0,
    parsed: bool = false,
    outline: ?Outline = null,
    width: i32 = 0,
    height: i32 = 0,
    density: f32 = 0,
    resolved: ?Resolved = null,

    pub fn frame(self: *FrameOutlineCache, state: FrameState, polygon_ready: bool, text: []const u8, width: i32, height: i32, density: f32) ?Resolved {
        if (!polygon_ready or state != .windowed or width <= 0 or height <= 0) return null;
        if (text.len > self.text.len) {
            const outline = (parse(text) catch return null) orelse return null;
            return resolveFitting(outline, @floatFromInt(width), @floatFromInt(height), density);
        }
        if (!self.parsed or !std.mem.eql(u8, self.text[0..self.len], text)) {
            self.outline = parse(text) catch null;
            @memcpy(self.text[0..text.len], text);
            self.len = text.len;
            self.parsed = true;
            self.width = 0;
        }
        const outline = self.outline orelse return null;
        if (self.width != width or self.height != height or self.density != density) {
            self.resolved = resolveFitting(outline, @floatFromInt(width), @floatFromInt(height), density);
            self.width = width;
            self.height = height;
            self.density = density;
        }
        return self.resolved;
    }
};

pub fn frameOutlineKey(text: []const u8, density: f32) u64 {
    if (text.len == 0) return 0;
    const density_bits: u32 = @bitCast(density);
    return std.hash.Wyhash.hash(density_bits, text) | 1;
}

/// Null for an empty text (no polygon: the rounded rectangle). An outline of
/// fewer than three or more than `max_points` points, a malformed coordinate, or
/// one whose edges cross is `InvalidShape`.
pub fn parse(text: []const u8) Error!?Outline {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    var outline: Outline = .{};
    var parts = std.mem.splitScalar(u8, trimmed, ',');
    while (parts.next()) |part| {
        if (outline.count == max_points) return error.InvalidShape;
        var words = std.mem.tokenizeAny(u8, part, " \t");
        const x = words.next() orelse return error.InvalidShape;
        const y = words.next() orelse return error.InvalidShape;
        if (words.next() != null) return error.InvalidShape;
        outline.points[outline.count] = .{ try parseAnchor(x), try parseAnchor(y) };
        outline.count += 1;
    }
    if (outline.count < 3) return error.InvalidShape;
    // Check the theme at a nominal size. Live frames also need resolveFitting:
    // opposite anchors can overtake each other when a window shrinks.
    const nominal = resolve(outline, 800, 600, 1);
    if (!simple(nominal)) return error.InvalidShape;
    return outline;
}

fn parseAnchor(word: []const u8) Error!Anchor {
    var text = word;
    const percent = text.len > 0 and text[text.len - 1] == '%';
    if (percent) text = text[0 .. text.len - 1];
    const value = std.fmt.parseFloat(f32, text) catch return error.InvalidShape;
    if (!std.math.isFinite(value) or (percent and @abs(value) > 100)) return error.InvalidShape;
    return .{ .value = @abs(value), .percent = percent, .far = std.math.signbit(value) };
}

/// The points in a frame of `width` x `height` logical px, `density` scaling the
/// px coordinates (a percent keeps its fraction). Inside the frame, clamped.
pub fn resolve(outline: Outline, width: f64, height: f64, density: f64) Resolved {
    var out: Resolved = .{ .count = outline.count };
    for (outline.points[0..outline.count], 0..) |point, i| {
        out.points[i] = .{ point[0].resolve(width, density), point[1].resolve(height, density) };
    }
    return out;
}

/// Resolve a frame outline only while its fixed cuts fit. Clamping alone can
/// turn a raised title step back toward a corner without crossing an edge,
/// leaving a technically simple polygon with a folded-looking rim.
pub fn resolveFitting(outline: Outline, width: f64, height: f64, density: f64) ?Resolved {
    for (outline.points[0..outline.count], 0..) |point, i| {
        const next = outline.points[(i + 1) % outline.count];
        for ([2]f64{ width, height }, 0..) |length, axis| {
            const start_value = point[axis];
            const end_value = next[axis];
            if (!start_value.percent and start_value.value * density > length) return null;
            // An edge joining fixed cuts at opposite ends must not reverse.
            // Check neighbors, not all anchors: cuts on different rows may
            // overlap in x without interfering with each other (likewise y).
            if (!start_value.percent and !end_value.percent and start_value.far != end_value.far and
                (@as(f64, start_value.value) + end_value.value) * density > length) return null;
        }
    }
    const resolved = resolve(outline, width, height, density);
    return if (usable(resolved)) resolved else null;
}

/// What the projection takes: at least three points, none the same as the next
/// (an edge needs a direction), no edges crossing (a window too narrow for its
/// outline folds it over itself). False falls back to the rounded rectangle.
pub fn usable(resolved: Resolved) bool {
    if (resolved.count < 3) return false;
    for (0..resolved.count) |i| {
        const first = resolved.points[i];
        const second = resolved.points[(i + 1) % resolved.count];
        if (first[0] == second[0] and first[1] == second[1]) return false;
    }
    return simple(resolved);
}

/// Signed distance, negative inside, to the polygon: the nearest edge, signed
/// by an even-odd crossing count. The same walk as `rediwm_sd_polygon`.
pub fn sdPolygon(resolved: Resolved, px: f64, py: f64) f64 {
    var distance_squared = (px - resolved.points[0][0]) * (px - resolved.points[0][0]) + (py - resolved.points[0][1]) * (py - resolved.points[0][1]);
    var sign: f64 = 1;
    for (0..resolved.count) |i| {
        const from = resolved.points[i];
        // Not `% r.count`: a division per edge was a third of a raster's time.
        const to = resolved.points[if (i + 1 == resolved.count) 0 else i + 1];
        const ex = to[0] - from[0];
        const ey = to[1] - from[1];
        const wx = px - from[0];
        const wy = py - from[1];
        const len2 = ex * ex + ey * ey;
        const h = std.math.clamp((wx * ex + wy * ey) / @max(len2, 1e-4), 0, 1);
        const bx = wx - ex * h;
        const by = wy - ey * h;
        distance_squared = @min(distance_squared, bx * bx + by * by);
        const above_start = py >= from[1];
        const below_end = py < to[1];
        const left_side = ex * wy > ey * wx;
        if ((above_start and below_end and left_side) or (!above_start and !below_end and !left_side)) sign = -sign;
    }
    return sign * @sqrt(distance_squared);
}

/// How many device pixels after this one, along a row or column, keep a
/// saturated coverage (wholly inside or wholly outside), given this pixel's
/// signed distance in device pixels. A distance changes by at most one per
/// pixel, so a raster asks for the next distance only where an edge can be.
pub fn saturatedRun(device_distance: f32) usize {
    const clear = @abs(device_distance) - 0.5 - 1e-3;
    return if (clear >= 1) @intFromFloat(clear) else 0;
}

/// What the outline looks like inside the box (`x`, `y`, `w`, `h`) grown by
/// `margin`: the edges that reach it, clipped to it and measured from its
/// origin, and whether its center is inside. A raster of the outline within
/// `margin` of the box, drawn from the box's origin, is the same while this is:
/// a corner keeps its key when the frame is resized, as far-edge anchors move
/// with the corner.
pub fn localKey(resolved: Resolved, x: f64, y: f64, w: f64, h: f64, margin: f64) u64 {
    var hasher = std.hash.Wyhash.init(resolved.count);
    const low = [2]f64{ x - margin, y - margin };
    const high = [2]f64{ x + w + margin, y + h + margin };
    for (0..resolved.count) |i| {
        const from = resolved.points[i];
        const to = resolved.points[(i + 1) % resolved.count];
        var enter: f64 = 0;
        var leave: f64 = 1;
        var reaches = true;
        for (0..2) |axis| {
            const delta = to[axis] - from[axis];
            if (delta == 0) {
                if (from[axis] < low[axis] or from[axis] > high[axis]) reaches = false;
                continue;
            }
            const at_low = (low[axis] - from[axis]) / delta;
            const at_high = (high[axis] - from[axis]) / delta;
            enter = @max(enter, @min(at_low, at_high));
            leave = @min(leave, @max(at_low, at_high));
        }
        if (!reaches or enter > leave) continue;
        // Whole 1/1024ths of a pixel: the same edge at another frame size must
        // not differ by the rounding of its far-edge anchor.
        const ends = [4]i64{
            quantize(from[0] + (to[0] - from[0]) * enter - x), quantize(from[1] + (to[1] - from[1]) * enter - y),
            quantize(from[0] + (to[0] - from[0]) * leave - x), quantize(from[1] + (to[1] - from[1]) * leave - y),
        };
        hasher.update(std.mem.asBytes(&ends));
    }
    hasher.update(&.{@intFromBool(sdPolygon(resolved, x + w / 2, y + h / 2) < 0)});
    return hasher.final();
}

fn quantize(value: f64) i64 {
    return @intFromFloat(@round(std.math.clamp(value, -1e9, 1e9) * 1024));
}

pub const Insets = struct { left: i32 = 0, right: i32 = 0 };

/// How far in from the left and right edges of a frame `width` wide the outline
/// is over the rows `top` to `bottom`: for each of nine rows the first and last
/// point inside, the greatest of them. Content laid out over those rows (a
/// titlebar's icon and controls) that starts this far in stays inside the
/// outline. A row the outline does not reach near an end (a notch) is left out
/// rather than pushing the content off, as is one that is entirely outside.
pub fn rowInsets(resolved: Resolved, width: f64, top: f64, bottom: f64) Insets {
    const reach: f64 = 160;
    var out: Insets = .{};
    const rows = 8;
    for (0..rows + 1) |row| {
        const y = top + (bottom - top) * @as(f64, @floatFromInt(row)) / rows;
        var crossings: [max_points]f64 = undefined;
        var count: usize = 0;
        for (0..resolved.count) |i| {
            const from = resolved.points[i];
            const to = resolved.points[(i + 1) % resolved.count];
            if ((from[1] <= y) != (to[1] <= y)) {
                crossings[count] = from[0] + (y - from[1]) * (to[0] - from[0]) / (to[1] - from[1]);
                count += 1;
            }
        }
        if (count < 2) continue;
        std.mem.sort(f64, crossings[0..count], {}, std.sort.asc(f64));
        if (crossings[0] < reach) out.left = @max(out.left, @as(i32, @intFromFloat(@ceil(crossings[0]))));
        const from_right = width - crossings[count - 1];
        if (from_right < reach) out.right = @max(out.right, @as(i32, @intFromFloat(@ceil(from_right))));
    }
    return out;
}

/// No two edges that do not share a vertex cross.
fn simple(resolved: Resolved) bool {
    for (0..resolved.count) |i| {
        var j = i + 2;
        while (j < resolved.count) : (j += 1) {
            if (i == 0 and j == resolved.count - 1) continue;
            if (cross(resolved.points[i], resolved.points[(i + 1) % resolved.count], resolved.points[j], resolved.points[(j + 1) % resolved.count])) return false;
        }
    }
    return true;
}

fn orient(origin: [2]f64, toward: [2]f64, point: [2]f64) f64 {
    return (toward[0] - origin[0]) * (point[1] - origin[1]) - (toward[1] - origin[1]) * (point[0] - origin[0]);
}

fn cross(first_start: [2]f64, first_end: [2]f64, second_start: [2]f64, second_end: [2]f64) bool {
    const side1 = orient(first_start, first_end, second_start);
    const side2 = orient(first_start, first_end, second_end);
    const side3 = orient(second_start, second_end, first_start);
    const side4 = orient(second_start, second_end, first_end);
    return ((side1 > 0) != (side2 > 0) and side1 != 0 and side2 != 0) and ((side3 > 0) != (side4 > 0) and side3 != 0 and side4 != 0);
}

test "shared frame shape keeps windowed rounding and gates polygons by actual capability" {
    const t = std.testing;
    try t.expectEqual(@as(f32, 10), FrameState.fromFlags(false, false).cornerRadius(10, 1));
    try t.expectEqual(@as(f32, 7.5), FrameState.windowed.cornerRadius(10, 0.75));
    try t.expectEqual(@as(f32, 10), FrameState.fromFlags(true, false).cornerRadius(10, 1));
    try t.expectEqual(@as(f32, 0), FrameState.maximized.cornerRadius(0, 1));
    try t.expectEqual(@as(f32, 0), FrameState.windowed.cornerRadius(0, 1));
    try t.expectEqual(@as(f32, 0), FrameState.fromFlags(false, true).cornerRadius(10, 1));

    const text = "0 10, 10 0, -0 0, -0 -0, 0 -0";
    var cache: FrameOutlineCache = .{};
    const first = cache.frame(.windowed, true, text, 100, 60, 1).?;
    try t.expectEqual(@as(f64, 10), first.points[0][1]);
    try t.expectEqualDeep(first, cache.frame(.windowed, true, text, 100, 60, 1).?);
    try t.expect(cache.frame(.windowed, false, text, 100, 60, 1) == null);
    try t.expect(cache.frame(.maximized, true, text, 100, 60, 1) == null);
    try t.expect(cache.frame(.fullscreen, true, text, 100, 60, 1) == null);
    const scaled = cache.frame(.windowed, true, text, 100, 60, 1.25).?;
    try t.expectEqual(@as(f64, 12.5), scaled.points[0][1]);
    try t.expect(cache.frame(.windowed, true, text, 8, 8, 1) == null);
    try t.expect(cache.frame(.windowed, true, "invalid", 100, 60, 1) == null);
    try t.expect(cache.frame(.windowed, true, text, 100, 60, 1) != null);
    try t.expect(frameOutlineKey(text, 1) != frameOutlineKey(text, 1.25));
    try t.expectEqual(@as(u64, 0), frameOutlineKey("", 1));
}

test {
    _ = @import("window_shape_tests.zig");
}
