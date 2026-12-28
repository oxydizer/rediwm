// Logical linear window-card metrics, shared by Classic and Clint.
// Clint's initial keyboard-only viewport keeps whole cards visible without
// animations; Classic uses the fractional scrolling/clip policy below.
const std = @import("std");

pub const card_width = 224;
pub const card_height = 220;
pub const stride = 244;
pub const panel_height = 284;
pub const margin = 16;
pub const card_top = 28;
pub const max_width = 1500;

pub const Viewport = struct {
    width: i32,
    height: i32,
    first: usize,
    count: usize,

    pub fn x(self: Viewport, index: usize) i32 {
        std.debug.assert(index < self.count);
        return margin + @as(i32, @intCast(index)) * stride;
    }

    /// The actual painted card rectangle includes its labels, as in Classic.
    /// Gaps, panel margins and the count label never select a client.
    pub fn hit(self: Viewport, px: f64, py: f64) ?usize {
        if (!std.math.isFinite(px) or !std.math.isFinite(py) or px < margin or
            py < card_top or py >= card_top + card_height or px >= @as(f64, @floatFromInt(self.width - margin))) return null;
        const local = px - margin;
        const row: usize = @intFromFloat(@floor(local / stride));
        if (row >= self.count or local - @as(f64, @floatFromInt(row * stride)) >= card_width) return null;
        return self.first + row;
    }
};

pub fn viewport(work_width: i32, work_height: i32, total: usize, selected: usize) ?Viewport {
    if (total == 0 or selected >= total or work_height < panel_height or work_width < card_width + 4 * margin) return null;
    const limit = @min(max_width, work_width - 2 * margin);
    const capacity: usize = @intCast(1 + @divTrunc(limit - 2 * margin - card_width, stride));
    const count = @min(capacity, total);
    const first = @min(selected -| (count / 2), total - count);
    return .{
        .width = 2 * margin + card_width + @as(i32, @intCast(count - 1)) * stride,
        .height = panel_height,
        .first = first,
        .count = count,
    };
}

test "linear switcher viewport bounds whole cards and keeps selection visible" {
    try std.testing.expect(viewport(287, 900, 5, 0) == null);
    try std.testing.expect(viewport(1200, 283, 5, 0) == null);
    const one = viewport(288, 284, 100, 99).?;
    try std.testing.expectEqual(@as(i32, 256), one.width);
    try std.testing.expectEqual(@as(usize, 99), one.first);
    try std.testing.expectEqual(@as(usize, 1), one.count);
    for (0..20) |selected| {
        const v = viewport(1920, 1200, 20, selected).?;
        try std.testing.expect(v.width <= max_width and v.first <= selected and selected < v.first + v.count);
        try std.testing.expectEqual(v.width - margin, v.x(v.count - 1) + card_width);
    }
}

/// Classic's fractional viewport: unlike the provisional whole-card viewport,
/// the selection stays centered and adjacent cards can be partly visible.
pub fn surfaceWidth(work_width: i32) i32 {
    return @min(max_width, work_width - 2 * margin);
}

pub fn cardBaseX(width: i32, index: usize) i32 {
    return @divTrunc(width - card_width, 2) + @as(i32, @intCast(index * stride));
}

pub fn clipPlacement(source: anytype, x: i32, y: i32, w: i32, h: i32, width: i32) ?struct { crop: @TypeOf(source), x: i32, y: i32, width: i32, height: i32 } {
    const left = @max(x, margin);
    const right = @min(x + w, width - margin);
    if (right <= left) return null;
    var crop = source;
    crop.x += source.width * @as(f64, @floatFromInt(left - x)) / @as(f64, @floatFromInt(w));
    crop.width = source.width * @as(f64, @floatFromInt(right - left)) / @as(f64, @floatFromInt(w));
    return .{ .crop = crop, .x = left, .y = y, .width = right - left, .height = h };
}

/// Hit testing samples the continuous animation, not the rounded draw offset.
pub fn hit(width: i32, total: usize, offset: f64, lx: f64, ly: f64) ?usize {
    if (ly < card_top or ly >= card_top + card_height) return null;
    for (0..total) |i| {
        const card_x: f64 = @floatFromInt(cardBaseX(width, i));
        const left = @max(card_x - offset, margin);
        const right = @min(card_x - offset + card_width, @as(f64, @floatFromInt(width - margin)));
        if (lx >= left and lx < right) return i;
    }
    return null;
}

pub fn fit(sw: f32, sh: f32) struct { aspect: f64, width: i32, height: i32 } {
    const fitted = @import("preview_geometry.zig").fit(sw, sh) orelse return .{ .aspect = 1, .width = 0, .height = 0 };
    return .{ .aspect = fitted.aspect, .width = fitted.width, .height = fitted.height };
}

test "Classic partial-card visibility, continuous hits and native aspect" {
    const FBox = struct { x: f64, y: f64, width: f64, height: f64 };
    const source: FBox = .{ .x = 20, .y = 30, .width = 448, .height = 440 };
    const clipped = clipPlacement(source, -10, 28, 224, 220, 500).?;
    try std.testing.expectEqual(@as(i32, 16), clipped.x);
    try std.testing.expectEqual(@as(i32, 198), clipped.width);
    try std.testing.expectEqual(@as(f64, 72), clipped.crop.x);
    try std.testing.expectEqual(@as(f64, 396), clipped.crop.width);
    try std.testing.expect(clipPlacement(source, 484, 28, 224, 220, 500) == null);
    try std.testing.expectEqual(@as(?usize, 0), hit(500, 2, 0.5, 137.5, 28));
    try std.testing.expectEqual(@as(?usize, null), hit(500, 2, 0.5, 361.5, 28));
    try std.testing.expectEqual(@as(?usize, null), hit(500, 2, 0.5, 137.5, 248));
    const thumbnail = fit(1920, 1080);
    try std.testing.expectEqual(@as(i32, 208), thumbnail.width);
    try std.testing.expectEqual(@as(i32, 117), thumbnail.height);
}

test "shared linear fit matches Classic floating point dimensions and aspect" {
    for (1..129) |w| for (1..129) |h| {
        const sw: f32 = @floatFromInt(w);
        const sh: f32 = @floatFromInt(h);
        const factor = @min(208 / sw, 140 / sh);
        const aspect: f64 = sw / sh;
        const got = fit(sw, sh);
        try std.testing.expectEqual(aspect, got.aspect);
        try std.testing.expectEqual(@max(1, @as(i32, @intFromFloat(@round(sw * factor)))), got.width);
        try std.testing.expectEqual(@max(1, @as(i32, @intFromFloat(@round(sh * factor)))), got.height);
    };
}

test "linear painted hit uses frozen viewport identity and half-open card bounds" {
    const t = std.testing;
    const v = viewport(800, 700, 9, 7).?;
    try t.expect(v.first > 0 and v.count < 9);
    for (0..v.count) |i| {
        const left: f64 = @floatFromInt(v.x(i));
        try t.expectEqual(@as(?usize, v.first + i), v.hit(left, card_top));
        try t.expectEqual(@as(?usize, v.first + i), v.hit(left + card_width - 0.001, card_top + card_height - 0.001));
        try t.expect(v.hit(left + card_width, card_top) == null);
        try t.expect(v.hit(left, card_top + card_height) == null);
    }
    try t.expect(v.hit(margin - 0.001, card_top) == null);
    try t.expect(v.hit(margin, card_top - 0.001) == null);
    try t.expect(v.hit(std.math.nan(f64), card_top) == null);
}
