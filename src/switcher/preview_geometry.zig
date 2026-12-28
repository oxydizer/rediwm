//! Backend-neutral thumbnail geometry, extracted from Classic's live
//! switcher. This module has no capture or surface ownership authority.
const std = @import("std");
pub const Size = struct { width: i32, height: i32 };
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Source = struct { x: f64, y: f64, width: f64, height: f64 };
pub const Placement = struct { left: i32, top: i32, right: i32, bottom: i32, crop: Source };
pub const Fitted = struct { width: i32, height: i32, aspect: f32 };
pub const max_cards = 8;
pub const max_depth = 8;
pub const max_layers = 32;

/// Integer coverage wholly inside a laid-out logical widget, as Classic's
/// preview cards already use. Reject malformed dimensions rather than
/// constructing a preview which can escape the retained panel.
pub fn inwardRect(x: f32, y: f32, w: f32, h: f32, inset: i32) ?Rect {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or
        !std.math.isFinite(w) or !std.math.isFinite(h) or w <= 0 or h <= 0 or inset < 0) return null;
    const left = @ceil(x);
    const top = @ceil(y);
    const right = @floor(x + w);
    const bottom = @floor(y + h);
    for ([_]f32{ left, top, right, bottom }) |edge| {
        // Widen the f32 coordinate before comparing with exact integer bounds.
        // At this magnitude f32 cannot represent every integer.
        const wide: f64 = edge;
        if (!std.math.isFinite(edge) or wide < -2147483000 or wide > 2147483000) return null;
    }
    const l = @as(i64, @intFromFloat(left)) + inset;
    const t = @as(i64, @intFromFloat(top)) + inset;
    const width = @as(i64, @intFromFloat(right)) - l - inset;
    const height = @as(i64, @intFromFloat(bottom)) - t - inset;
    if (width <= 0 or height <= 0) return null;
    return .{
        .x = std.math.cast(i32, l) orelse return null,
        .y = std.math.cast(i32, t) orelse return null,
        .width = std.math.cast(i32, width) orelse return null,
        .height = std.math.cast(i32, height) orelse return null,
    };
}

pub fn intersection(a: Rect, b: Rect) ?Rect {
    if (a.width <= 0 or a.height <= 0 or b.width <= 0 or b.height <= 0) return null;
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const bottom = @min(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (right <= x or bottom <= y) return null;
    return .{ .x = x, .y = y, .width = @intCast(right - x), .height = @intCast(bottom - y) };
}

pub fn contains(outer: Rect, inner: Rect) bool {
    return if (intersection(outer, inner)) |clipped| std.meta.eql(inner, clipped) else false;
}

test "inward preview slot and full visibility preserve fractional card edges" {
    const t = std.testing;
    const slot = inwardRect(6.25, 10.25, 30.5, 28.5, 2).?;
    try t.expectEqual(Rect{ .x = 9, .y = 13, .width = 25, .height = 23 }, slot);
    try t.expect(contains(.{ .x = 0, .y = 0, .width = 40, .height = 40 }, slot));
    try t.expect(!contains(.{ .x = 0, .y = 14, .width = 40, .height = 40 }, slot));
    try t.expect(!contains(.{ .x = 0, .y = 0, .width = 33, .height = 40 }, slot));
    try t.expect(inwardRect(0, 0, 3, 3, 2) == null);
    try t.expect(inwardRect(2147483648.0, 0, 256, 20, 0) == null);
    try t.expect(inwardRect(-2147483648.0, 0, 256, 20, 0) == null);
    try t.expect(inwardRect(2147482880.0, 0, 256, 20, 0) == null);
    try t.expectEqual(Rect{ .x = 2147482624, .y = 0, .width = 256, .height = 20 }, inwardRect(2147482624.0, 0, 256, 20, 0).?);
}

/// Size a Classic linear preview within its existing 208x140 logical slot.
pub fn fit(sw: f32, sh: f32) ?Fitted {
    return fitWithin(sw, sh, 208, 140);
}

/// The same aspect-preserving fit for other live preview consumers.
pub fn fitWithin(sw: f32, sh: f32, max_w: i32, max_h: i32) ?Fitted {
    if (!std.math.isFinite(sw) or !std.math.isFinite(sh) or sw <= 0 or sh <= 0 or max_w <= 0 or max_h <= 0) return null;
    // Shell preview boxes are at most a few thousand pixels. The bound also
    // prevents f32 rounding above the i32 conversion range.
    if (max_w > 32768 or max_h > 32768) return null;
    const factor = @min(@as(f32, @floatFromInt(max_w)) / sw, @as(f32, @floatFromInt(max_h)) / sh);
    const aspect = sw / sh;
    if (!std.math.isFinite(factor) or !std.math.isFinite(aspect)) return null;
    return .{
        .aspect = aspect,
        .width = @max(1, @as(i32, @intFromFloat(@round(sw * factor)))),
        .height = @max(1, @as(i32, @intFromFloat(@round(sh * factor)))),
    };
}

/// Scale each clipped edge, then round it exactly once, so adjacent
/// subsurfaces share an edge even when the thumbnail is at fractional scale.
/// Crop in source-buffer coordinates using the actual committed viewport.
pub fn placement(root: Size, layer: Rect, source: Source, preview: Size) ?Placement {
    if (root.width <= 0 or root.height <= 0 or layer.width <= 0 or layer.height <= 0 or preview.width <= 0 or preview.height <= 0) return null;
    if (!std.math.isFinite(source.x) or !std.math.isFinite(source.y) or !std.math.isFinite(source.width) or !std.math.isFinite(source.height) or source.width <= 0 or source.height <= 0) return null;
    const fx = @as(f64, @floatFromInt(preview.width)) / @as(f64, @floatFromInt(root.width));
    const fy = @as(f64, @floatFromInt(preview.height)) / @as(f64, @floatFromInt(root.height));
    // Widen before addition for malicious or retired surface geometry.
    const x1 = @max(layer.x, 0);
    const y1 = @max(layer.y, 0);
    const x2 = @min(@as(i64, layer.x) + layer.width, root.width);
    const y2 = @min(@as(i64, layer.y) + layer.height, root.height);
    if (x2 <= x1 or y2 <= y1) return null;
    const left: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x1)) * fx));
    const top: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y1)) * fy));
    const right: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x2)) * fx));
    const bottom: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y2)) * fy));
    if (right <= left or bottom <= top) return null;
    const w: f64 = @floatFromInt(layer.width);
    const h: f64 = @floatFromInt(layer.height);
    return .{ .left = left, .top = top, .right = right, .bottom = bottom, .crop = .{
        .x = source.x + source.width * @as(f64, @floatFromInt(@as(i64, x1) - layer.x)) / w,
        .y = source.y + source.height * @as(f64, @floatFromInt(@as(i64, y1) - layer.y)) / h,
        .width = source.width * @as(f64, @floatFromInt(x2 - x1)) / w,
        .height = source.height * @as(f64, @floatFromInt(y2 - y1)) / h,
    } };
}

test "Classic linear preview fit preserves 208 by 140 bounds and aspect" {
    const t = std.testing;
    try t.expectEqual(Fitted{ .width = 208, .height = 117, .aspect = 1920.0 / 1080.0 }, fit(1920, 1080).?);
    try t.expectEqual(Fitted{ .width = 79, .height = 140, .aspect = 1080.0 / 1920.0 }, fit(1080, 1920).?);
    try t.expectEqual(Fitted{ .width = 140, .height = 140, .aspect = 1 }, fit(128, 128).?);
    try t.expect(fit(0, 100) == null);
    try t.expect(fit(std.math.inf(f32), 100) == null);
    try t.expectEqual(Fitted{ .width = 120, .height = 60, .aspect = 2 }, fitWithin(400, 200, 120, 100).?);
    try t.expect(fitWithin(100, 100, 0, 100) == null);
}

test "Classic thumbnail crops negative subsurface offset and viewport source" {
    const t = std.testing;
    const at = placement(.{ .width = 100, .height = 60 }, .{ .x = -20, .y = 40, .width = 80, .height = 40 }, .{ .x = 8, .y = 12, .width = 160, .height = 80 }, .{ .width = 125, .height = 75 }).?;
    try t.expectEqual(Placement{ .left = 0, .top = 50, .right = 75, .bottom = 75, .crop = .{ .x = 48, .y = 12, .width = 120, .height = 40 } }, at);
}

test "adjacent odd size subsurfaces share fractional thumbnail edge" {
    const t = std.testing;
    const root: Size = .{ .width = 101, .height = 77 };
    const a = placement(root, .{ .x = 0, .y = 0, .width = 51, .height = 77 }, .{ .x = 0, .y = 0, .width = 51, .height = 77 }, .{ .width = 125, .height = 95 }).?;
    const b = placement(root, .{ .x = 51, .y = 0, .width = 50, .height = 77 }, .{ .x = 0, .y = 0, .width = 50, .height = 77 }, .{ .width = 125, .height = 95 }).?;
    try t.expectEqual(a.right, b.left);
    try t.expectEqual(@as(i32, 125), b.right);
    try t.expectEqual(@as(i32, 95), b.bottom);
}

test "nonintersection and malformed geometry do not become preview pixels" {
    const root: Size = .{ .width = 100, .height = 100 };
    const src: Source = .{ .x = 0, .y = 0, .width = 30, .height = 20 };
    const to: Size = .{ .width = 125, .height = 125 };
    try std.testing.expect(placement(root, .{ .x = std.math.maxInt(i32), .y = 0, .width = 30, .height = 20 }, src, to) == null);
    try std.testing.expect(placement(root, .{ .x = -60, .y = 0, .width = 30, .height = 20 }, src, to) == null);
    try std.testing.expect(placement(root, .{ .x = 0, .y = 0, .width = 30, .height = 20 }, src, .{ .width = 0, .height = 125 }) == null);
}
