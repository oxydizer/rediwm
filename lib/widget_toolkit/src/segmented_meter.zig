//! Equal segments in logical pixels, indexed from the first lit end.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const SegmentedMeter = struct {
    bounds: Rect,
    count: usize,
    gap: f32,

    /// Keep the arithmetic order of each direction for fractional pixel edges.
    /// The caller supplies enough space for the gaps and chooses which cells to light.
    pub fn segment(self: SegmentedMeter, comptime direction: enum { right, up }, index: usize) Rect {
        std.debug.assert(index < self.count);
        var box = self.bounds;
        const count: f32 = @floatFromInt(self.count);
        switch (direction) {
            .right => {
                box.w = (box.w - self.gap * @as(f32, @floatFromInt(self.count - 1))) / count;
                box.x += @as(f32, @floatFromInt(index)) * (box.w + self.gap);
            },
            .up => {
                const pitch = (box.h + self.gap) / count;
                box.y = box.y + box.h - @as(f32, @floatFromInt(index + 1)) * pitch + self.gap;
                box.h = pitch - self.gap;
            },
        }
        return box;
    }
};

test "single segment and fractional horizontal spacing" {
    const bounds: Rect = .{ .x = 54, .y = 37, .w = 142, .h = 6 };
    var meter: SegmentedMeter = .{ .bounds = bounds, .count = 1, .gap = 4 };
    try std.testing.expectEqual(bounds, meter.segment(.right, 0));
    meter.count = 3;
    const middle = meter.segment(.right, 1);
    try std.testing.expectEqual(Rect{ .x = 102.66667, .y = 37, .w = 44.666668, .h = 6 }, middle);
}

test "vertical segments start at the bottom with no outer gap" {
    const meter: SegmentedMeter = .{ .bounds = .{ .x = 9, .y = 4.5, .w = 12, .h = 17.5 }, .count = 3, .gap = 2 };
    try std.testing.expectEqual(Rect{ .x = 9, .y = 17.5, .w = 12, .h = 4.5 }, meter.segment(.up, 0));
    try std.testing.expectEqual(Rect{ .x = 9, .y = 4.5, .w = 12, .h = 4.5 }, meter.segment(.up, 2));
}
