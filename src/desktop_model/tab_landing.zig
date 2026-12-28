//! Plan strip positions without borrowing window or protocol objects.
//! The strip supplies the same segment type and snap rules used by the UI.
pub const Drag = union(enum) { window: usize, tab: u32 };
pub const Landing = struct {
    index: usize,
    action: union(enum) {
        window: ?usize,
        segment: struct { slot: usize, index: usize },
        join: ?usize,
    },
};

pub const Boundary = struct {
    index: usize,
    hit: ?struct { segment: usize, index: usize } = null,
};

/// Both ends are inclusive. At a shared edge the first matching segment wins.
pub fn boundary(comptime Tabs: type, segments: []const Tabs.Segment, to: usize, key: u32) Boundary {
    const snapped = Tabs.snapToBoundary(to, segments, key);
    for (segments, 0..) |segment, i| {
        if (segment.owner != key or snapped < segment.start or snapped > segment.start + segment.len) continue;
        return .{ .index = snapped, .hit = .{ .segment = i, .index = snapped - segment.start } };
    }
    return .{ .index = snapped };
}

pub fn across(comptime Tabs: type, shown: []const Tabs.Segment, member_slots: []const usize, total: usize, own_start: usize, to: usize, drag: Drag, member_count: usize) ?Landing {
    // The destination counts tabs after removing the dragged tab.
    var rest: [Tabs.max_members]Tabs.Segment = undefined;
    var slots: [Tabs.max_members]usize = undefined;
    var count: usize = 0;
    var shift: usize = 0;
    for (shown, member_slots[0..shown.len]) |segment, slot| {
        if (segment.start == own_start) {
            shift = 1;
            if (drag == .window) continue;
            rest[count] = .{ .start = segment.start, .len = segment.len - 1, .owner = segment.owner };
        } else rest[count] = .{ .start = segment.start - shift, .len = segment.len, .owner = segment.owner };
        slots[count] = slot;
        count += 1;
    }
    const segments = rest[0..count];
    if (drag == .window) {
        const edge = Tabs.snapToEdge(to, segments, total - 1);
        var index: ?usize = null;
        for (segments, slots[0..count]) |segment, slot| {
            if (segment.start == edge) index = if (slot > drag.window) slot - 1 else slot;
        }
        return .{ .index = edge, .action = .{ .window = index } };
    }
    const result = boundary(Tabs, segments, to, drag.tab);
    if (result.hit) |hit| return .{ .index = result.index, .action = .{ .segment = .{ .slot = slots[hit.segment], .index = hit.index } } };
    if (member_count >= Tabs.max_members) return null;
    var index: ?usize = null;
    for (segments, slots[0..count]) |segment, slot| {
        if (segment.start == result.index) index = slot;
    }
    return .{ .index = result.index, .action = .{ .join = index } };
}

test "shared edges prefer the first segment and removal shifts later slots" {
    const expect = @import("std").testing.expect;
    const Tabs = struct {
        pub const max_members = 3;
        pub const Segment = struct { start: usize, len: usize, owner: u32 };
        pub fn snapToBoundary(to: usize, _: []const Segment, _: u32) usize {
            return to;
        }
        pub fn snapToEdge(to: usize, _: []const Segment, _: usize) usize {
            return to;
        }
    };
    const shown = [_]Tabs.Segment{
        .{ .start = 0, .len = 1, .owner = 1 },
        .{ .start = 1, .len = 2, .owner = 1 },
    };
    const hit = boundary(Tabs, &shown, 1, 1).hit.?;
    try expect(hit.segment == 0 and hit.index == 1);
    const slots = [_]usize{ 0, 2 };
    const moved = across(Tabs, &shown, &slots, 3, 0, 0, .{ .window = 0 }, 3).?;
    try expect(moved.index == 0 and moved.action.window == 1);
    try expect(across(Tabs, &shown, &slots, 3, 1, 2, .{ .tab = 2 }, 3) == null);
}
