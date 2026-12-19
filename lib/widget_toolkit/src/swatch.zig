//! Color swatch borders in logical pixels. The host owns selection and paint.
const Rect = @import("geometry.zig").Rect;

pub const Geometry = struct {
    border_width: f32,
    ring: ?Rect,
};

/// Keep the inset even for undersized swatches. The renderer handles empty boxes.
pub fn geometry(bounds: Rect, selected: bool) Geometry {
    if (!selected) return .{ .border_width = 1, .ring = null };
    const inset = 3;
    return .{
        .border_width = 2,
        .ring = .{
            .x = bounds.x + inset,
            .y = bounds.y + inset,
            .w = bounds.w - 2 * inset,
            .h = bounds.h - 2 * inset,
        },
    };
}

test "selection thickens the border and adds a symmetric inset ring" {
    const testing = @import("std").testing;
    const bounds: Rect = .{ .x = 1.25, .y = -2.5, .w = 26, .h = 32 };
    const plain = geometry(bounds, false);
    try testing.expectEqual(1, plain.border_width);
    try testing.expect(plain.ring == null);
    const selected = geometry(bounds, true);
    try testing.expectEqual(2, selected.border_width);
    try testing.expectEqual(Rect{ .x = 4.25, .y = 0.5, .w = 20, .h = 26 }, selected.ring.?);
    const tiny = geometry(.{ .x = 0, .y = 0, .w = 5, .h = 6 }, true);
    try testing.expectEqual(Rect{ .x = 3, .y = 3, .w = -1, .h = 0 }, tiny.ring.?);
}
