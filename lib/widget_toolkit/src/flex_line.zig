//! Main-axis sizing and spacing for a single row or column.
const std = @import("std");

pub const FlexLine = struct {
    size: f32,
    count: usize,
    gap: f32,

    pub const Justify = enum { start, center, end, space_between, space_around };
    pub const Spacing = struct { offset: f32 = 0, gap: f32 = 0 };

    fn gapTotal(line: FlexLine) f32 {
        return line.gap * @as(f32, @floatFromInt(line.count -| 1));
    }

    /// Space per unit of flex weight after reserving all non-flex sizes and gaps.
    pub fn flexUnit(line: FlexLine, fixed_total: f32, weight: f32) f32 {
        const remaining = @max(0, line.size - fixed_total - line.gapTotal());
        return if (weight > 0) remaining / weight else 0;
    }

    /// Pass the sum of final child sizes, excluding gaps. Distributed modes
    /// replace the requested gap with a share of the remaining space.
    pub fn spacing(line: FlexLine, content: f32, justify: Justify) Spacing {
        if (line.count == 0) return .{};
        const remaining = @max(0, line.size - content);
        return switch (justify) {
            .start => .{ .gap = line.gap },
            .center => .{ .offset = @max(0, remaining - line.gapTotal()) / 2, .gap = line.gap },
            .end => .{ .offset = @max(0, remaining - line.gapTotal()), .gap = line.gap },
            .space_between => .{ .gap = if (line.count > 1) remaining / @as(f32, @floatFromInt(line.count - 1)) else 0 },
            .space_around => blk: {
                const gap = remaining / @as(f32, @floatFromInt(line.count));
                break :blk .{ .offset = gap / 2, .gap = gap };
            },
        };
    }
};

test "fixed gaps reduce both the flex budget and the alignment offset" {
    const line = FlexLine{ .size = 100, .count = 3, .gap = 2.5 };
    try std.testing.expectEqual(@as(f32, 15), line.flexUnit(35, 4));
    try std.testing.expectEqual(@as(f32, 0), line.flexUnit(98, 4));
    try std.testing.expectEqual(@as(f32, 0), line.flexUnit(35, 0));
    try std.testing.expectEqual(FlexLine.Spacing{ .offset = 17.5, .gap = 2.5 }, line.spacing(60, .center));
    try std.testing.expectEqual(FlexLine.Spacing{ .offset = 35, .gap = 2.5 }, line.spacing(60, .end));
    try std.testing.expectEqual(FlexLine.Spacing{ .gap = 2.5 }, line.spacing(110, .center));
}

test "distributed gaps handle empty, single and overfull lines" {
    const line = FlexLine{ .size = 100, .count = 2, .gap = 12 };
    try std.testing.expectEqual(FlexLine.Spacing{ .gap = 5 }, line.spacing(95, .space_between));
    try std.testing.expectEqual(FlexLine.Spacing{ .offset = 10, .gap = 20 }, line.spacing(60, .space_around));
    try std.testing.expectEqual(FlexLine.Spacing{}, line.spacing(110, .space_between));
    const single = FlexLine{ .size = 100, .count = 1, .gap = 12 };
    try std.testing.expectEqual(FlexLine.Spacing{}, single.spacing(60, .space_between));
    try std.testing.expectEqual(FlexLine.Spacing{ .offset = 20, .gap = 40 }, single.spacing(60, .space_around));
    const empty = FlexLine{ .size = 100, .count = 0, .gap = 12 };
    try std.testing.expectEqual(FlexLine.Spacing{}, empty.spacing(0, .space_around));
}
