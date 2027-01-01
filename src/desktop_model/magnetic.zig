//! Logical coordinates and dwell policy for docking a floating window.
pub const preview_ms = 1500;
pub const dock_ms = 500;

pub const Rank = struct {
    distance: u64,
    overlap: i64,

    /// Consider candidates front to back. An exact tie keeps the first.
    pub fn betterThan(self: Rank, current: ?Rank) bool {
        const other = current orelse return true;
        return self.distance < other.distance or
            (self.distance == other.distance and self.overlap > other.overlap);
    }
};

pub fn rank(target: anytype, right: bool, x: i64, y: i64, width: i64, height: i64) ?Rank {
    const left: i64 = target.x;
    const top: i64 = target.y;
    const delta = if (right) x - left else left + target.width - (x + width);
    if (width <= 0 or height <= 0 or 2 * delta + width < 0) return null;
    return .{
        .distance = @abs(delta),
        .overlap = @max(0, @min(y + height, top + target.height) - @max(y, top)),
    };
}

test "opposite edges mirror and ties prefer overlap then stacking order" {
    const expect = @import("std").testing.expect;
    const target = .{ .x = -701, .y = 20, .width = 701, .height = 601 };
    const nearest = rank(target, true, -690, 40, 250, 300).?;
    const mirrored = rank(target, false, -261, 40, 250, 300).?;
    try expect(!nearest.betterThan(mirrored) and !mirrored.betterThan(nearest));
    try expect(nearest.betterThan(rank(target, true, -690, 580, 250, 300)));
    try expect(nearest.betterThan(rank(target, true, -689, 20, 250, 500)));
    try expect(rank(target, true, -900, 20, 200, 300) == null);
}
