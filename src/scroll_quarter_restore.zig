//! Returns a window from a quarter stack to its former scrolling column.
const std = @import("std");
const scroll = @import("scroll_layout.zig");

pub const Saved = struct { workspace: u8, placement: Return };

pub const Return = struct {
    direction: scroll.Direction,
    width: f64,
    previous: ?scroll.Key,
    next: ?scroll.Key,
    partner: scroll.Key,
    side: scroll.Side,

    /// Only a window that actually left a column of its own gets a return.
    /// A window that entered the strip from floating still returns to floating.
    pub fn fromSnap(before: *const scroll.Strip, after: *const scroll.Strip, key: scroll.Key) ?Return {
        const source = before.locate(key) orelse return null;
        const destination = after.locate(key) orelse return null;
        if (before.direction != after.direction or before.columnCount(key) != 1 or after.columnCount(key) < 2) return null;
        const partner = anchorAt(after, destination.column, key) orelse return null;
        const prior_partner = before.locate(partner) orelse return null;
        return .{
            .direction = before.direction,
            .width = before.widthOf(key).?,
            .previous = if (source.column > 0) anchorAt(before, source.column - 1, key) else null,
            .next = anchorAt(before, source.column + 1, key),
            .partner = partner,
            .side = if (source.column < prior_partner.column) .before else .after,
        };
    }

    /// Prefer the former slot between live neighbors. If they went away,
    /// leave the stack on the same side relative to the original partner.
    /// Never move a window that already left that stack by another action.
    pub fn drop(self: Return, strip: *const scroll.Strip, key: scroll.Key) ?scroll.Drop {
        if (self.direction != strip.direction) return null;
        const source = strip.locate(key) orelse return null;
        const partner = strip.locate(self.partner) orelse return null;
        if (source.column != partner.column) return null;
        if (self.previous) |previous| {
            if (strip.contains(previous)) return .{ .column = .{ .anchor = previous, .side = .after } };
        }
        if (self.next) |next| {
            if (strip.contains(next)) return .{ .column = .{ .anchor = next, .side = .before } };
        }
        return .{ .column = .{ .anchor = self.partner, .side = self.side } };
    }
};

fn anchorAt(strip: *const scroll.Strip, index: usize, except: scroll.Key) ?scroll.Key {
    if (index >= strip.columns.items.len) return null;
    for (strip.columns.items[index].cells.items) |cell| {
        if (cell.member.active and cell.member.cover == .none and cell.member.key.id != except.id) return cell.member.key;
    }
    return null;
}

test "quarter restore returns a removed scrolling column on either side" {
    const a = std.testing.allocator;
    const keys = [_]scroll.Key{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } };
    for ([_]usize{ 0, 1 }) |source| {
        var before: scroll.Strip = .{};
        defer before.deinit(a);
        for (keys, 0..) |key, i| try before.insertColumn(a, .{ .key = key }, i, if (i == source) 0.4 else 0.5);
        var after = try before.clone(a);
        defer after.deinit(a);
        const key = keys[source];
        after.remove(a, key);
        try std.testing.expect(try after.insertDrop(a, .{ .key = key }, .{ .join = .{
            .anchor = keys[1 - source],
            .side = if (source == 0) .after else .before,
        } }, 0.5));
        const back = Return.fromSnap(&before, &after, key).?;
        try std.testing.expectEqual(@as(f64, 0.4), back.width);
        try std.testing.expect(Return.fromSnap(&after, &after, key) == null); // already in a stack
        try std.testing.expect(Return.fromSnap(&before, &after, .{ .id = 4 }) == null); // previously floating
        const target = back.drop(&after, key).?;
        after.remove(a, key);
        try std.testing.expect(try after.insertDrop(a, .{ .key = key }, target, back.width));
        try std.testing.expect(after.eql(&before));
        try std.testing.expect(back.drop(&after, key) == null); // stale after leaving the stack
    }
}
