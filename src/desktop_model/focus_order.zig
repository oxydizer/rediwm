//! Read-only focus decisions over host-provided stack order. No mutation,
//! surface access, or input delivery. Both walks retain Classic's depth cap.
const std = @import("std");

pub const max_depth = 8;

pub fn holder(stack: anytype, owner: anytype) @TypeOf(owner) {
    var current = owner;
    for (0..max_depth) |_| {
        var iterator = stack.frontToBack();
        current = while (iterator.next()) |candidate| {
            if (candidate == current or !candidate.in_world) continue;
            // Skip the owner lookup for the common unparented case.
            if (stack.parented(candidate) and candidate.owner() == current and candidate.isModal()) break candidate;
        } else break;
    }
    return current;
}

/// Snapshot before raising anything. The host raises outermost first.
pub fn owners(window: anytype, buffer: *[max_depth]@TypeOf(window)) []const @TypeOf(window) {
    var count: usize = 0;
    var current = window;
    while (count < buffer.len and current.isModal()) : (count += 1) {
        current = current.owner() orelse break;
        buffer[count] = current;
    }
    return buffer[0..count];
}

/// The forward traversal skips the current window before checking visibility.
/// The reverse traversal stops at the first visible window, even if current.
pub fn cycle(comptime Item: type, list: anytype, comptime previous: bool, comptime visible: anytype) ?struct { target: Item, move_to_back: ?Item } {
    if (list.length() < 2) return null;
    const current = if (previous) list.first() orelse return null else null;
    var iterator = list.iterator(if (previous) .forward else .reverse);
    while (iterator.next()) |candidate| {
        if (previous and candidate == current) continue;
        if (!visible(candidate)) continue;
        if (!previous and candidate == list.first()) return null;
        return .{ .target = candidate, .move_to_back = current };
    }
    return null;
}

const Window = struct {
    in_world: bool = true,
    modal: bool = true,
    parent: ?*Window = null,

    fn owner(self: *Window) ?*Window {
        return self.parent;
    }

    fn isModal(self: *Window) bool {
        return self.modal;
    }
};

const Stack = struct {
    items: []Window,
    index: usize = 0,

    reverse: bool = false,

    fn length(self: Stack) usize {
        return self.items.len;
    }

    fn first(self: Stack) ?*Window {
        return if (self.items.len == 0) null else &self.items[0];
    }

    fn iterator(self: Stack, comptime direction: enum { forward, reverse }) Stack {
        return .{ .items = self.items, .reverse = direction == .reverse };
    }

    fn frontToBack(self: Stack) Stack {
        return self;
    }

    fn next(self: *Stack) ?*Window {
        if (self.index == self.items.len) return null;
        defer self.index += 1;
        return &self.items[if (self.reverse) self.items.len - 1 - self.index else self.index];
    }

    fn parented(_: Stack, window: *Window) bool {
        return window.parent != null;
    }
};

test "first mapped modal wins at each level and both walks are bounded" {
    var items: [12]Window = @splat(.{});
    const stack: Stack = .{ .items = &items };
    for (1..items.len) |i| items[i].parent = &items[i - 1];
    try std.testing.expect(holder(stack, &items[0]) == &items[8]);
    var buffer: [max_depth]*Window = undefined;
    const chain = owners(&items[11], &buffer);
    try std.testing.expect(chain.len == 8 and chain[0] == &items[10] and chain[7] == &items[3]);
    items[2].parent = &items[0];
    try std.testing.expect(holder(stack, &items[0]) == &items[1]);
    items[1].in_world = false;
    items[3].modal = false;
    try std.testing.expect(holder(stack, &items[0]) == &items[2]);
    items[2].modal = false;
    try std.testing.expect(holder(stack, &items[0]) == &items[0]);
}

test "cycle skips hidden windows and rotates only on previous" {
    var items: [4]Window = @splat(.{});
    const stack: Stack = .{ .items = &items };
    const visible = struct {
        fn check(window: *Window) bool {
            return window.in_world;
        }
    }.check;
    items[1].in_world = false;
    const next = cycle(*Window, stack, false, visible).?;
    try std.testing.expect(next.target == &items[3] and next.move_to_back == null);
    const prev = cycle(*Window, stack, true, visible).?;
    try std.testing.expect(prev.target == &items[2] and prev.move_to_back == &items[0]);
    items[2].in_world = false;
    items[3].in_world = false;
    try std.testing.expect(cycle(*Window, stack, false, visible) == null);
    try std.testing.expect(cycle(*Window, stack, true, visible) == null);
}
