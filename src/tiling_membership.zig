//! Decisions before and after a workspace layout pass. The host collects
//! live facts, runs the selected layout and applies the resulting placements.
const std = @import("std");
const layout = @import("auto_layout.zig");

pub fn floatsBySize(scrolling: bool, limits: anytype) bool {
    // A strip has room for fixed-size windows and respects both size limits.
    return !scrolling and !@import("window_command_model.zig").resizable(limits);
}

pub const Admission = struct { active: bool, cover: layout.Cover };

pub fn admit(tiles: bool, scrolling: bool, state: anytype, minimized: bool) Admission {
    const active = tiles and !state.excluded and (if (scrolling) !minimized else !state.suspended);
    return .{ .active = active, .cover = if (scrolling and active) state.cover else .none };
}

/// During launch handoff, an excluded replacement may still contribute
/// constraints to an existing leaf but must never create one.
pub fn include(members: *std.ArrayList(layout.Member), allocator: std.mem.Allocator, member: layout.Member, excluded: bool) !void {
    for (members.items) |*candidate| {
        if (std.meta.eql(candidate.key, member.key)) return candidate.merge(member);
    }
    if (!excluded) try members.append(allocator, member);
}

pub fn conflicting(member: layout.Member) bool {
    return (member.max_width > 0 and member.min_width > member.max_width) or
        (member.max_height > 0 and member.min_height > member.max_height);
}

/// Only decide after merging all constraints. A cover retains its slot.
pub fn finalize(members: []layout.Member) void {
    for (members) |*member| {
        if (member.cover == .none and conflicting(member.*)) member.active = false;
    }
}

pub const Placement = enum { strip, tree, clear, retain };

pub fn placement(scrolling: bool, state: anytype, minimized: bool) Placement {
    if (scrolling and !state.excluded and !minimized) return .strip;
    if (!state.excluded and !state.suspended) return .tree;
    return if (state.excluded) .clear else .retain;
}

test "excluded handoff tightens an existing leaf before conflict resolution" {
    var members: std.ArrayList(layout.Member) = .empty;
    defer members.deinit(std.testing.allocator);
    const replacement: layout.Member = .{ .key = .{ .id = 9 }, .max_width = 10, .active = false };
    try include(&members, std.testing.allocator, replacement, true);
    try std.testing.expectEqual(@as(usize, 0), members.items.len);
    try include(&members, std.testing.allocator, .{ .key = replacement.key, .min_width = 20 }, false);
    try include(&members, std.testing.allocator, replacement, true);
    try std.testing.expectEqual(@as(usize, 1), members.items.len);
    try std.testing.expect(members.items[0].active);
    finalize(members.items);
    try std.testing.expect(!members.items[0].active);
}

test "maximized strip members remain active unless minimized" {
    const state = .{ .excluded = false, .suspended = true, .cover = layout.Cover.maximized };
    try std.testing.expect(admit(true, true, state, false).cover == .maximized);
    try std.testing.expect(!admit(true, true, state, true).active);
    try std.testing.expect(placement(true, state, false) == .strip);
    try std.testing.expect(placement(false, state, false) == .retain);
}
