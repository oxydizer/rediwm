//! One scroll axis in logical pixels. Both extents exclude container padding.
const std = @import("std");

pub const ScrollViewport = struct {
    content: f32,
    visible: f32,

    pub fn maxOffset(self: ScrollViewport) f32 {
        return @max(0, self.content - self.visible);
    }

    pub fn clampOffset(self: ScrollViewport, offset: f32) f32 {
        return std.math.clamp(offset, 0, self.maxOffset());
    }

    /// Target coordinates are relative to the start of the content.
    /// If both edges overflow, the leading edge takes precedence.
    pub fn reveal(self: ScrollViewport, offset: f32, start: f32, extent: f32) f32 {
        const end = start + extent;
        const target = if (start < offset)
            start
        else if (end > offset + self.visible)
            end - self.visible
        else
            offset;
        return self.clampOffset(target);
    }
};

test "offset bounds follow the visible extent, including an empty viewport" {
    const view = ScrollViewport{ .content = 100.5, .visible = 60 };
    try std.testing.expectEqual(0, view.clampOffset(-1));
    try std.testing.expectEqual(10.25, view.clampOffset(10.25));
    try std.testing.expectEqual(40.5, view.clampOffset(90));
    try std.testing.expectEqual(0, (ScrollViewport{ .content = 50, .visible = 60 }).clampOffset(7));
    try std.testing.expectEqual(50, (ScrollViewport{ .content = 50, .visible = 0 }).maxOffset());
}

test "reveal keeps visible targets still and bounds either edge" {
    const view = ScrollViewport{ .content = 300, .visible = 100 };
    try std.testing.expectEqual(50, view.reveal(50, 50, 100));
    try std.testing.expectEqual(20, view.reveal(50, 20, 160));
    try std.testing.expectEqual(70, view.reveal(50, 60, 110));
    try std.testing.expectEqual(0, view.reveal(50, -20, 10));
    try std.testing.expectEqual(200, view.reveal(50, 290, 30));
}

test "reveal clamps a stale offset after resize even when the target still fits" {
    var view = ScrollViewport{ .content = 300.5, .visible = 100 };
    const bottom = view.reveal(0, 280, 20.5);
    try std.testing.expectEqual(200.5, bottom);

    // The last row still fits at the old offset, but leaving it there would
    // expose empty space below the content.
    view.visible = 150.25;
    const resized = view.reveal(bottom, 280, 20.5);
    try std.testing.expectEqual(150.25, resized);
    try std.testing.expectEqual(resized, view.reveal(resized, 280, 20.5));
}
