//! Numbered workspaces only. The second bank of panorama slots never
//! participates. Membership, selection and output ownership stay with hosts.
const std = @import("std");

pub const count = @bitSizeOf(u32);

pub fn bit(id: u32) u32 {
    return @as(u32, 1) << @intCast(id - 1);
}

pub fn numbered(slots: anytype) u32 {
    var existing: u32 = 0;
    for (slots[0..count], 1..) |slot, id| {
        if (slot.exists) existing |= bit(@intCast(id));
    }
    return existing;
}

/// Scan once, visiting the current ID last. An empty Classic bank has
/// no destination. Clint includes its active ID even during import.
pub fn next(current: u32, existing: u32, forward: bool) ?u32 {
    std.debug.assert(current != 0);
    const from = current - 1;
    for (1..count + 1) |step| {
        const offset: u32 = @intCast(step);
        const index = if (forward) (from + offset) % count else (from + count - offset) % count;
        if (existing & bit(index + 1) != 0) return index + 1;
    }
    return null;
}

test "numbered slots and native masks cycle through the same sparse workspaces" {
    const t = std.testing;
    var slots: [2 * count]struct { exists: bool = false } = @splat(.{});
    slots[count].exists = true;
    try t.expect(next(1, numbered(&slots), true) == null);
    const ids = [_]u32{ 1, 5, 19, 32 };
    for (ids) |id| slots[id - 1].exists = true;
    const mask: u32 = 0x80040011;
    try t.expectEqual(mask, numbered(&slots));
    for ([_]u32{ numbered(&slots), mask }) |existing| {
        for (ids, 0..) |id, i| {
            try t.expectEqual(ids[(i + 1) % ids.len], next(id, existing, true).?);
            try t.expectEqual(ids[(i + ids.len - 1) % ids.len], next(id, existing, false).?);
        }
        try t.expectEqual(@as(u32, 5), next(3, existing, true).?);
        try t.expectEqual(@as(u32, 1), next(3, existing, false).?);
    }
    for ([_]bool{ false, true }) |forward| {
        try t.expectEqual(@as(u32, 32), next(32, bit(32), forward).?);
    }
}
