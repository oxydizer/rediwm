//! Circular avatar geometry in logical pixels. The host supplies the image
//! or paints the fallback silhouette with its own palette.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const Layout = struct {
    radius: f32,
    border_width: f32,
    image: Rect,
    head: Rect,
    shoulders: Rect,
};

/// The ring insets only the image. The silhouette stays centered in the
/// original square whether the ring is visible or hidden.
pub fn layout(x: f32, y: f32, size: f32, ring: bool) Layout {
    const inset: f32 = if (ring) size / 60 else 0;
    const inner = size - 2 * inset;
    const head = size * 0.28;
    const width = size * 0.55;
    return .{
        .radius = size / 2,
        .border_width = if (ring) size / 80 else 0,
        .image = .{ .x = x + inset, .y = y + inset, .w = inner, .h = inner },
        .head = .{ .x = x + (size - head) / 2, .y = y + size * 0.21, .w = head, .h = head },
        .shoulders = .{ .x = x + (size - width) / 2, .y = y + size * 0.55, .w = width, .h = size * 0.29 },
    };
}

test "the lock avatar leaves room inside the ring at a fractional origin" {
    const ringed = layout(3.5, 4.25, 120, true);
    try std.testing.expectEqual(@as(f32, 60), ringed.radius);
    try std.testing.expectEqual(@as(f32, 1.5), ringed.border_width);
    try std.testing.expectEqual(Rect{ .x = 5.5, .y = 6.25, .w = 116, .h = 116 }, ringed.image);
    const plain = layout(3.5, 4.25, 120, false);
    try std.testing.expectEqual(@as(f32, 0), plain.border_width);
    try std.testing.expectEqual(Rect{ .x = 3.5, .y = 4.25, .w = 120, .h = 120 }, plain.image);
    try std.testing.expectEqual(plain.head, ringed.head);
    try std.testing.expectEqual(plain.shoulders, ringed.shoulders);
}

test "the fallback silhouette centers both shapes in a small account row" {
    const row = layout(2, 3, 28, false);
    try std.testing.expectApproxEqAbs(@as(f32, 16), row.head.x + row.head.w / 2, 0.0001);
    try std.testing.expectEqual(row.head.w, row.head.h);
    try std.testing.expectApproxEqAbs(@as(f32, 8.88), row.head.y, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 16), row.shoulders.x + row.shoulders.w / 2, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 18.4), row.shoulders.y, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 8.12), row.shoulders.h, 0.0001);
}
