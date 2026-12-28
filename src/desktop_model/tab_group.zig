//! Ordering and selection for a strip made of several windows. Member
//! indices and visible segment indices differ when a strip is unpublished.
const std = @import("std");

pub const Admission = enum { insert, reorder, full };

pub fn admission(count: usize, same_group: bool, limit: usize) Admission {
    if (same_group) return .reorder;
    return if (count < limit) .insert else .full;
}

pub fn fits(present: usize, incoming: usize, limit: usize) bool {
    return present + incoming <= limit;
}

/// Count the destination without the moved member. Null appends.
pub fn insert(members: anytype, member: anytype, index: ?usize) void {
    const len = members.items.len;
    members.insertAssumeCapacity(@min(index orelse len, len), member);
}

pub fn move(members: anytype, from: usize, index: ?usize) void {
    const member = members.orderedRemove(from);
    insert(members, member, index);
}

pub fn successor(removed: usize, remaining: usize) usize {
    return @min(removed, remaining - 1);
}

pub fn step(tabs: anytype, forward: bool) ?usize {
    const count = tabs.len;
    if (count < 2) return null;
    const current = for (tabs, 0..) |tab, i| {
        if (tab.active) break i;
    } else return null;
    return if (forward) (current + 1) % count else (current + count - 1) % count;
}

pub fn leavesSegment(items: anytype, forward: bool, selected: u64) bool {
    if (items.len == 0) return true;
    const edge = if (forward) items[items.len - 1] else items[0];
    return edge.id == selected;
}

test "reorder remains available at capacity and removal follows the former slot" {
    const t = std.testing;
    try t.expect(admission(64, true, 64) == .reorder);
    try t.expect(admission(64, false, 64) == .full);
    try t.expect(fits(60, 4, 64) and !fits(60, 5, 64));
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(t.allocator);
    try list.appendSlice(t.allocator, &.{ 11, 22, 33 });
    move(&list, 0, null);
    try t.expectEqualSlices(u32, &.{ 22, 33, 11 }, list.items);
    move(&list, 2, 0);
    try t.expectEqualSlices(u32, &.{ 11, 22, 33 }, list.items);
    try t.expect(successor(2, 2) == 1 and successor(0, 2) == 0);
}

test "cycling wraps across the combined strip only at a client's edge" {
    const t = std.testing;
    const tabs = [_]struct { id: u64, active: bool }{ .{ .id = 7, .active = true }, .{ .id = 9, .active = false } };
    try t.expect(step(&tabs, false).? == 1 and step(tabs[0..1], true) == null);
    try t.expect(leavesSegment(&tabs, false, 7) and !leavesSegment(&tabs, true, 7));
    try t.expect(leavesSegment(tabs[0..0], true, 7));
}
