//! Visit only numbered workspaces, wrapping once and considering the
//! current slot last. The caller excludes any companion panorama slots.
const std = @import("std");

pub fn next(slots: anytype, current: u8, forward: bool) ?u8 {
    std.debug.assert(current != 0);
    const from: usize = current - 1;
    const count = slots.len;
    for (1..count + 1) |step| {
        const index = if (forward) (from + step) % count else (from + count - step) % count;
        if (slots[index].exists) return @intCast(index + 1);
    }
    return null;
}

test "cycle sparse workspace bank in either direction" {
    const t = std.testing;
    var slots: [32]struct { exists: bool = false } = @splat(.{});
    try t.expect(next(&slots, 1, true) == null);
    slots[31].exists = true;
    try t.expectEqual(@as(u8, 32), next(&slots, 32, false).?);
    const ids = [_]u8{ 1, 5, 19, 32 };
    for (ids) |id| slots[id - 1].exists = true;
    for (ids, 0..) |id, i| {
        try t.expectEqual(ids[(i + 1) % ids.len], next(&slots, id, true).?);
        try t.expectEqual(ids[(i + ids.len - 1) % ids.len], next(&slots, id, false).?);
    }
    try t.expectEqual(@as(u8, 5), next(&slots, 3, true).?);
    try t.expectEqual(@as(u8, 1), next(&slots, 3, false).?);
}
