//! Single-line field geometry in logical pixels.
const Rect = @import("geometry.zig").Rect;

pub const Accessory = struct {
    side: f32,
    /// Space between this square and the text.
    gap: f32,
};

pub const Options = struct {
    horizontal_padding: f32,
    leading: ?Accessory = null,
    trailing: ?Accessory = null,
};

pub const Layout = struct {
    text: Rect,
    leading: ?Rect = null,
    trailing: ?Rect = null,
};

/// The leading square starts at the padding. The trailing square has
/// equal top, bottom and right insets. Both keep their positions even
/// when they overlap and no width remains for text.
pub fn arrange(box: Rect, opts: Options) Layout {
    var out: Layout = .{ .text = box };
    var left = box.x + opts.horizontal_padding;
    var right = box.x + box.w - opts.horizontal_padding;
    if (opts.leading) |leading| {
        const side = @min(box.h, leading.side);
        out.leading = .{ .x = left, .y = box.y + (box.h - side) / 2, .w = side, .h = side };
        left += side + leading.gap;
    }
    if (opts.trailing) |trailing| {
        const side = @min(trailing.side, box.h);
        const inset = (box.h - side) / 2;
        const trailing_x = box.x + box.w - inset - side;
        out.trailing = .{ .x = trailing_x, .y = box.y + inset, .w = side, .h = side };
        right = @min(right, trailing_x - trailing.gap);
    }
    out.text.x = left;
    out.text.w = @max(0, right - left);
    return out;
}

test "narrow field caps accessories at its height and keeps the text origin" {
    const expectEqual = @import("std").testing.expectEqual;
    const result = arrange(.{ .x = 0.5, .y = 1, .w = 12, .h = 10.5 }, .{
        .horizontal_padding = 2,
        .leading = .{ .side = 16, .gap = 2.5 },
        .trailing = .{ .side = 32, .gap = 4 },
    });
    try expectEqual(Rect{ .x = 2.5, .y = 1, .w = 10.5, .h = 10.5 }, result.leading.?);
    try expectEqual(Rect{ .x = 2, .y = 1, .w = 10.5, .h = 10.5 }, result.trailing.?);
    try expectEqual(Rect{ .x = 15.5, .y = 1, .w = 0, .h = 10.5 }, result.text);
}

test "fractional trailing slot respects both the gap and the padding" {
    const expectEqual = @import("std").testing.expectEqual;
    const box: Rect = .{ .x = 1, .y = 2, .w = 100, .h = 24.5 };
    var opts: Options = .{ .horizontal_padding = 5, .trailing = .{ .side = 16, .gap = 3.5 } };
    const result = arrange(box, opts);
    try expectEqual(Rect{ .x = 80.75, .y = 6.25, .w = 16, .h = 16 }, result.trailing.?);
    try expectEqual(Rect{ .x = 6, .y = 2, .w = 71.25, .h = 24.5 }, result.text);
    opts.horizontal_padding = 25;
    try expectEqual(@as(f32, 50), arrange(box, opts).text.w);
}
