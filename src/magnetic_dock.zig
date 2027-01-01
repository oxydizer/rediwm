//! Logical frame geometry. Visit candidates front to back and replace
//! only on strict improvement, so equal distances preserve stacking.
const std = @import("std");

pub const preview_ms = 1500;
pub const join_ms = 500;

pub fn distance(left: bool, held: anytype, other: @TypeOf(held)) ?i64 {
    if (@as(i64, other.y) + other.height <= held.y or @as(i64, held.y) + held.height <= other.y) return null;
    const gap = if (left) @as(i64, other.x) - held.x - held.width else @as(i64, held.x) - other.x - other.width;
    return if (gap >= 0) gap else null;
}

// A nonzero ID means preview has already frozen the candidate. A
// different window cannot inherit the remaining dwell, even at the same box.
pub fn eligible(frozen: u64, id: u64, best: i64, left: bool, held: anytype, other: @TypeOf(held)) ?i64 {
    if (id == 0 or (frozen != 0 and frozen != id)) return null;
    const gap = distance(left, held, other) orelse return null;
    return if (gap < best) gap else null;
}

// Apply the held half's deviation from the stock split to the opposite
// half, keeping both outer boundaries and the exact rounded gap.
pub fn vacancy(left: bool, base: anytype, held: @TypeOf(base), opposite: @TypeOf(base)) ?@TypeOf(base) {
    if (held.y != base.y or held.height != base.height or
        (if (left) held.x != base.x else @as(i64, held.x) + held.width != @as(i64, base.x) + base.width)) return null;
    const delta = @as(i64, held.width) - base.width;
    var box = opposite;
    box.width = std.math.cast(i32, @as(i64, opposite.width) - delta) orelse return null;
    if (box.width <= 0) return null;
    if (left) box.x = std.math.cast(i32, @as(i64, opposite.x) + delta) orelse return null;
    return box;
}

test "magnetic half mirrors nearest opposing edge and preserves odd split and gap" {
    const Box = struct { x: i32, y: i32 = 0, width: i32, height: i32 = 600 };
    const a: Box = .{ .x = -1000, .width = 496 };
    const b: Box = .{ .x = -496, .width = 497 };
    const wider: Box = .{ .x = a.x, .width = 530 };
    const narrower: Box = .{ .x = -462, .width = 463 };
    try std.testing.expectEqual(narrower, vacancy(true, a, wider, b).?);
    try std.testing.expectEqual(wider, vacancy(false, b, narrower, a).?);
    try std.testing.expect(distance(true, a, b).? == 8 and distance(false, b, a).? == 8);
    try std.testing.expect(distance(true, a, b).? < distance(true, a, .{ .x = -400, .width = 100 }).?);
    const first = eligible(0, 10, 100, true, a, b).?;
    try std.testing.expect(eligible(0, 11, first, true, a, b) == null);
    try std.testing.expect(eligible(10, 11, 100, true, a, b) == null);
    try std.testing.expect(eligible(10, 10, 100, true, a, b).? == first);
    try std.testing.expect(distance(false, a, b) == null);
    try std.testing.expect(distance(true, a, .{ .x = -400, .y = 600, .width = 100 }) == null);
    try std.testing.expect(vacancy(true, a, .{ .x = a.x, .width = 993 }, b) == null);
}
