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

// When the configured gap is zero there is no external gutter to grab.
// Reserve only the outermost three logical pixels of the inner painted rim,
// not the titlebar, corners, or the other control segments.
pub fn zeroGapInnerRim(left: bool, gap: u32, box: anytype, depth: i32, header: i32, x: f64, y: f64) bool {
    if (gap != 0 or depth <= 0) return false;
    const w: f64 = @floatFromInt(box.width);
    const h: f64 = @floatFromInt(box.height);
    const rim: f64 = @floatFromInt(@min(depth, 3));
    const top: f64 = @floatFromInt(depth + header);
    const bottom: f64 = h - @as(f64, @floatFromInt(depth));
    if (y < top or y >= bottom) return false;
    return if (left) x >= w - rim and x < w else x >= 0 and x < rim;
}

test "zero-gap half tiles retain a narrow mirrored grab on the painted inner rim" {
    const box = .{ .width = @as(i32, 768), .height = @as(i32, 916) };
    const expect = @import("std").testing.expect;
    try expect(zeroGapInnerRim(true, 0, box, 7, 35, 765, 400));
    try expect(zeroGapInnerRim(true, 0, box, 7, 35, 767.8, 400));
    try expect(zeroGapInnerRim(false, 0, box, 7, 35, 0.2, 400));
    try expect(!zeroGapInnerRim(true, 0, box, 7, 35, 764.9, 400));
    try expect(!zeroGapInnerRim(false, 0, box, 7, 35, 3, 400));
    try expect(!zeroGapInnerRim(true, 0, box, 7, 35, 0, 400));
    try expect(!zeroGapInnerRim(false, 0, box, 7, 35, 767, 400));
    try expect(!zeroGapInnerRim(true, 0, box, 7, 35, 767, 41));
    try expect(!zeroGapInnerRim(true, 0, box, 7, 35, 767, 909));
    try expect(!zeroGapInnerRim(true, 8, box, 7, 35, 767, 400));
}
