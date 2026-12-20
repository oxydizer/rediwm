//! A horizontal run of equal-width tabs after the host reserves controls.
const std = @import("std");

pub const TabViewport = struct {
    first: usize,
    count: usize,
    width: f32,

    pub const Sizing = struct {
        min_width: f32,
        max_width: f32,
        gap: f32,
    };

    /// Each tab reserves a trailing gap. A lone visible tab may shrink
    /// below min_width. An empty strip still computes a one-slot width.
    pub fn fit(space: f32, total: usize, requested_first: usize, sizing: Sizing) TabViewport {
        const available = @max(1, space);
        const pitch = @max(1, sizing.min_width + sizing.gap);
        const capacity: usize = @intFromFloat(@floor(available / pitch));
        const count = @min(total, @max(1, capacity));
        const share = available / @as(f32, @floatFromInt(@max(1, count)));
        return .{
            .first = @min(requested_first, total -| count),
            .count = count,
            .width = @max(1, @min(sizing.max_width, share - sizing.gap)),
        };
    }
};

test "tab viewport clamps the last page and respects the exact pitch boundary" {
    const sizing: TabViewport.Sizing = .{ .min_width = 85, .max_width = 170, .gap = 4 };
    try std.testing.expectEqual(TabViewport{ .first = 1, .count = 2, .width = 85 }, TabViewport.fit(178, 3, std.math.maxInt(usize), sizing));
    try std.testing.expectEqual(TabViewport{ .first = 2, .count = 1, .width = 170 }, TabViewport.fit(177.5, 3, 2, sizing));
    try std.testing.expectEqual(TabViewport{ .first = 0, .count = 2, .width = 96.25 }, TabViewport.fit(200.5, 2, 1, sizing));
}

test "empty and undersized tab viewports keep a nonzero width" {
    const sizing: TabViewport.Sizing = .{ .min_width = 85, .max_width = 170, .gap = 4 };
    try std.testing.expectEqual(TabViewport{ .first = 0, .count = 0, .width = 96 }, TabViewport.fit(100, 0, 5, sizing));
    try std.testing.expectEqual(TabViewport{ .first = 0, .count = 1, .width = 1 }, TabViewport.fit(-2, 3, 0, sizing));
}
