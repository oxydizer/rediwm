//! Shared drawer reveal geometry for notification card decks.
const std = @import("std");
pub const Motion = @import("ui").drawer_motion.Motion;

pub const row_gap: f32 = 8;
pub const peek_step: f32 = 7;

pub const DeckGeometry = struct {
    front_height: f32,
    older_heights: []const f32,
    fraction: f32,

    fn reveal(self: DeckGeometry) f32 {
        return std.math.clamp(self.fraction, 0, 1);
    }

    pub fn olderHeight(self: DeckGeometry) f32 {
        var h: f32 = 0;
        for (self.older_heights) |row_height| h += row_gap + row_height;
        return h;
    }

    pub fn peekCount(self: DeckGeometry) usize {
        return @min(self.older_heights.len, 2);
    }

    pub fn peekOffset(self: DeckGeometry, layer: usize) f32 {
        if (layer >= self.peekCount()) return 0;
        return @as(f32, @floatFromInt(layer + 1)) * peek_step * (1 - self.reveal());
    }

    pub fn visibleOlderHeight(self: DeckGeometry) f32 {
        return self.olderHeight() * self.reveal();
    }

    // Use the same height for paint clipping and for the next deck's origin.
    pub fn height(self: DeckGeometry) f32 {
        const peek_height = @as(f32, @floatFromInt(self.peekCount())) * peek_step * (1 - self.reveal());
        return self.front_height + @max(peek_height, self.visibleOlderHeight());
    }

    /// Newest card has index zero. Older cards cannot receive pointer events
    /// through the clipped portion during expansion/collapse.
    pub fn cardAt(self: DeckGeometry, y: f32) ?usize {
        if (y < 0 or y >= self.front_height + self.visibleOlderHeight()) return null;
        if (y < self.front_height) return 0;
        var top = self.front_height + row_gap;
        for (self.older_heights, 1..) |h, i| {
            if (y >= top and y < top + h) return i;
            top += h + row_gap;
        }
        return null;
    }
};

test "one card has no deck edges or hidden older targets" {
    const g: DeckGeometry = .{ .front_height = 80, .older_heights = &.{}, .fraction = 0 };
    try std.testing.expectEqual(@as(usize, 0), g.peekCount());
    try std.testing.expectEqual(@as(f32, 80), g.height());
    try std.testing.expectEqual(@as(?usize, 0), g.cardAt(79));
    try std.testing.expectEqual(@as(?usize, null), g.cardAt(80));
}

test "collapsed deck exposes two edges but no older cards" {
    const g: DeckGeometry = .{ .front_height = 80, .older_heights = &.{ 60, 100, 40 }, .fraction = 0 };
    try std.testing.expectEqual(@as(usize, 2), g.peekCount());
    try std.testing.expectEqual(@as(f32, 7), g.peekOffset(0));
    try std.testing.expectEqual(@as(f32, 14), g.peekOffset(1));
    try std.testing.expectEqual(@as(f32, 94), g.height());
    try std.testing.expectEqual(@as(?usize, null), g.cardAt(90));
}

test "unfold clips hit targets to the displayed geometry and settles in order" {
    var g: DeckGeometry = .{ .front_height = 80, .older_heights = &.{ 60, 100 }, .fraction = 0.5 };
    try std.testing.expectEqual(@as(f32, 88), g.visibleOlderHeight());
    try std.testing.expectEqual(@as(?usize, 1), g.cardAt(100));
    try std.testing.expectEqual(@as(?usize, 2), g.cardAt(160));
    try std.testing.expectEqual(@as(?usize, null), g.cardAt(168));
    g.fraction = 1;
    try std.testing.expectEqual(@as(f32, 256), g.height());
    try std.testing.expectEqual(@as(f32, 0), g.peekOffset(1));
    try std.testing.expectEqual(@as(?usize, 2), g.cardAt(255));
}

test "two independent notification decks reuse Editor motion reversibly" {
    var first: Motion = .{};
    var second: Motion = .{};
    first.snap(false);
    second.snap(false);
    _ = first.step(10, true);
    _ = first.step(90, true);
    try std.testing.expect(first.fraction(true) > 0);
    try std.testing.expectEqual(@as(f32, 0), second.fraction(false));
    const sampled = first.fraction(true);
    _ = first.step(90, false);
    try std.testing.expectEqual(sampled, first.fraction(false));
    _ = first.step(400, false);
    try std.testing.expectEqual(@as(f32, 0), first.fraction(false));
    try std.testing.expect(!first.step(420, false));
}
