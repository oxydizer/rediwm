const std = @import("std");
const Rect = @import("geometry.zig").Rect;

/// Layout coordinates to widget-local pixels: `x * scale + offset_x`.
pub const ArrangementView = struct {
    scale: f32 = 1,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    /// Fits every item into a `width` × `height` widget, leaving half the
    /// smallest screen free on each side so there is room to drop one there.
    /// Items supply integer x, y, width and height fields. Labels stay with the host.
    pub fn fit(width: f32, height: f32, items: anytype, padding: f32) ArrangementView {
        if (items.len == 0) return .{};
        var min_x: f32 = std.math.floatMax(f32);
        var min_y: f32 = std.math.floatMax(f32);
        var max_x: f32 = -std.math.floatMax(f32);
        var max_y: f32 = -std.math.floatMax(f32);
        var small_w: f32 = std.math.floatMax(f32);
        var small_h: f32 = std.math.floatMax(f32);
        for (items) |item| {
            const x: f32 = @floatFromInt(item.x);
            const y: f32 = @floatFromInt(item.y);
            const w: f32 = @floatFromInt(@max(1, item.width));
            const h: f32 = @floatFromInt(@max(1, item.height));
            min_x = @min(min_x, x);
            min_y = @min(min_y, y);
            max_x = @max(max_x, x + w);
            max_y = @max(max_y, y + h);
            small_w = @min(small_w, w);
            small_h = @min(small_h, h);
        }
        const extent_w = (max_x - min_x) + small_w;
        const extent_h = (max_y - min_y) + small_h;
        const scale = @min(@max(1, width - 2 * padding) / extent_w, @max(1, height - 2 * padding) / extent_h);
        return .{
            .scale = scale,
            .offset_x = width / 2 - (min_x + max_x) / 2 * scale,
            .offset_y = height / 2 - (min_y + max_y) / 2 * scale,
        };
    }

    /// Project one item using the same view for drawing and pointer hits.
    pub fn tile(view: ArrangementView, origin_x: f32, origin_y: f32, item: anytype, tile_gap: f32) Rect {
        const inset = tile_gap / 2;
        return .{
            .x = origin_x + view.offset_x + @as(f32, @floatFromInt(item.x)) * view.scale + inset,
            .y = origin_y + view.offset_y + @as(f32, @floatFromInt(item.y)) * view.scale + inset,
            .w = @max(1, @as(f32, @floatFromInt(item.width)) * view.scale - tile_gap),
            .h = @max(1, @as(f32, @floatFromInt(item.height)) * view.scale - tile_gap),
        };
    }
};

test "negative origins leave a half-tile margin and gaps inset both edges" {
    const Item = struct { x: i32, y: i32, width: i32, height: i32 };
    const items = [_]Item{
        .{ .x = -100, .y = -50, .width = 100, .height = 100 },
        .{ .x = 0, .y = -50, .width = 100, .height = 100 },
    };
    const view = ArrangementView.fit(320, 220, &items, 10);
    try std.testing.expectEqual(@as(f32, 1), view.scale);
    try std.testing.expectEqual(Rect{ .x = 61.5, .y = 60.75, .w = 98, .h = 98 }, view.tile(0.5, -0.25, items[0], 2));
    try std.testing.expectEqual(ArrangementView{}, ArrangementView.fit(0, 0, items[0..0], 10));
    const tiny = ArrangementView.fit(0, 0, &items, 10);
    try std.testing.expectEqual(@as(f32, 1), tiny.tile(0, 0, items[1], 2).w);
}
