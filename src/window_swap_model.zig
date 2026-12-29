//! Read-only scrolling-strip queries. Null permits ordinary snap fallback.
//! An unavailable neighbor blocks it.
const std = @import("std");
const scroll = @import("scroll_layout.zig");
const snap = @import("snap_model.zig");

pub fn direction(slot: anytype) ?scroll.Side {
    return switch (slot) {
        .left, .top_left, .bottom_left => .before,
        .right, .top_right, .bottom_right => .after,
        else => null,
    };
}

pub const Target = struct {
    key: scroll.Key,
    last: scroll.Key,
    whole_column: bool,
    join_tile: ?snap.Tile,
};

pub const Choice = union(enum) { target: Target, unavailable };

pub fn choose(strip: *const scroll.Strip, source: scroll.Key, slot: anytype, side: scroll.Side) ?Choice {
    const whole_column = slot == .left or slot == .right;
    // Floating windows still use the ordinary snap rules.
    const at = strip.locate(source) orelse return null;
    const adjacent = strip.adjacentWindows(source, side) orelse {
        // A covered neighbor blocks the command. At a strip end, retain the
        // legacy half snap (including unstacking into an empty side).
        return if (!whole_column or strip.nextShown(at.column, side) != null) .unavailable else null;
    };
    const single = std.meta.eql(adjacent.first, adjacent.last);
    const key = if (slot == .bottom_left or slot == .bottom_right) adjacent.last else adjacent.first;
    const join_tile: ?snap.Tile = if (!whole_column and single) switch (slot) {
        .top_left => .top_left,
        .top_right => .top_right,
        .bottom_left => .bottom_left,
        .bottom_right => .bottom_right,
        else => unreachable,
    } else null;
    return .{ .target = .{ .key = key, .last = adjacent.last, .whole_column = whole_column, .join_tile = join_tile } };
}

pub fn columnBox(first: scroll.Box, last: scroll.Box) scroll.Box {
    var rect = first;
    rect.height = last.y + last.height - rect.y;
    return rect;
}

pub fn joinSide(tile: snap.Tile) scroll.Side {
    return if (tile == .top_left or tile == .top_right) .before else .after;
}

test "corners block fallback at a strip end and choose the split beside a single neighbor" {
    const Slot = enum { left, right, top_left, top_right, bottom_left, bottom_right };
    var strip: scroll.Strip = .{};
    defer strip.deinit(std.testing.allocator);
    var members = [_]scroll.Member{ .{ .key = .{ .id = 1 }, .order = 1 }, .{ .key = .{ .id = 2 }, .order = 2 } };
    try strip.sync(std.testing.allocator, &members, .{ .x = 0, .y = 0, .width = 900, .height = 600 }, 10, .{});
    const source = members[0].key;
    try std.testing.expect(choose(&strip, source, Slot.left, .before) == null);
    try std.testing.expect(choose(&strip, source, Slot.top_left, .before).? == .unavailable);
    const target = choose(&strip, source, Slot.bottom_right, .after).?.target;
    try std.testing.expect(target.key.id == 2 and target.join_tile == .bottom_right);
    try std.testing.expect(joinSide(target.join_tile.?) == .after);
}
