//! Which window a layout undo entry restores, whether an operation is worth
//! undoing, and what a restore may change about a window's current state.
//! Hosts own the snapshots, the live windows and the restore order. A
//! `layout` is a `snap_model.Layout`.
const std = @import("std");
const SizeConstraints = @import("resize.zig").Geometry(@import("geometry.zig").Edges).SizeConstraints;

pub const Identity = struct {
    id: u64,
    /// A window that replaces a placeholder keeps its insertion order.
    order: u64,
    /// Behind the front of a tab group: the front held the group's layout.
    group_hidden: bool,
};

/// The live window a saved entry restores, or null when it closed or had no
/// layout of its own. A tab group's layout belongs to the group: it applies
/// to whichever member is in front now. `live` has a `Window` type and finds
/// one with `byId` and `byOrder`; its `front` gives a window's group front,
/// or the window itself.
pub fn target(saved: Identity, live: anytype) ?@TypeOf(live).Window {
    if (saved.group_hidden) return null;
    return live.front(live.byId(saved.id) orelse live.byOrder(saved.order) orelse return null);
}

pub const Membership = struct {
    workspace: u8,
    floating: bool,
    floating_override: ?bool,
};

/// What the user or the client did to a window apart from its layout.
pub const State = struct {
    minimized: bool,
    fullscreen: bool,
    maximized: bool,
};

/// Whether the operation changed where a window belongs or its layout.
pub fn moved(saved: Membership, saved_layout: anytype, live: Membership, live_layout: @TypeOf(saved_layout)) bool {
    return !std.meta.eql(saved, live) or !std.meta.eql(saved_layout, live_layout);
}

/// Whether a window's own rectangle counts as part of the layout: tiles take
/// theirs from the tree.
pub fn ownsGeometry(layout: anytype, state: State) bool {
    return layout == .floating and !state.minimized and !state.fullscreen;
}

/// A pane drop unmaximizes as part of the move, so undoing it starts there.
pub fn leavesMaximized(layout: anytype, pane_transfer: bool, state: State) bool {
    return pane_transfer and layout != .maximized and state.maximized and !state.fullscreen;
}

pub const Forced = enum { none, fullscreen, maximized };

/// The forced layout to apply again on the workspace's current output, which
/// may differ after undoing a transfer or after output migration.
pub fn forced(layout: anytype, pane_transfer: bool, state: State) Forced {
    if (state.fullscreen) return .fullscreen;
    return if (state.maximized or (pane_transfer and layout == .maximized)) .maximized else .none;
}

/// Whether the saved layout returns. Undo does not unminimize a window or
/// leave fullscreen or maximize merely because another tile was rearranged.
pub fn restores(layout: anytype, state: State) bool {
    return !state.minimized and !state.fullscreen and !state.maximized and layout != .maximized;
}

/// A saved floating size within the client's limits now.
pub fn restoredSize(width: i32, height: i32, limits: SizeConstraints) struct { width: i32, height: i32 } {
    return .{
        .width = within(width, limits.min_width, limits.max_width),
        .height = within(height, limits.min_height, limits.max_height),
    };
}

fn within(size: i32, min: i32, max: i32) i32 {
    const least = @max(size, @max(1, min));
    return if (max > 0) @min(least, max) else least;
}

const testing = std.testing;
const TestLayout = union(enum) { floating, maximized, tiled: u8, automatic };

test "a saved entry follows its window through replacement, closing and tab groups" {
    const Live = struct {
        pub const Window = u64;
        fn byId(_: @This(), id: u64) ?u64 {
            return if (id == 1 or id == 2) id else null;
        }
        fn byOrder(_: @This(), order: u64) ?u64 {
            return if (order == 30) 3 else null;
        }
        // Window 2 is behind window 1.
        fn front(_: @This(), window: u64) u64 {
            return if (window == 2) 1 else window;
        }
    };
    const live: Live = .{};
    try testing.expectEqual(@as(?u64, 1), target(.{ .id = 1, .order = 30, .group_hidden = false }, live));
    try testing.expectEqual(@as(?u64, 1), target(.{ .id = 2, .order = 20, .group_hidden = false }, live));
    try testing.expectEqual(@as(?u64, 3), target(.{ .id = 9, .order = 30, .group_hidden = false }, live));
    try testing.expectEqual(@as(?u64, null), target(.{ .id = 9, .order = 90, .group_hidden = false }, live));
    try testing.expectEqual(@as(?u64, null), target(.{ .id = 1, .order = 10, .group_hidden = true }, live));
}

test "only a pane transfer may change maximize, and fullscreen always wins" {
    const tiled: TestLayout = .{ .tiled = 1 };
    const plain: State = .{ .minimized = false, .fullscreen = false, .maximized = false };
    const maximized: State = .{ .minimized = false, .fullscreen = false, .maximized = true };
    const both: State = .{ .minimized = false, .fullscreen = true, .maximized = true };
    try testing.expect(leavesMaximized(tiled, true, maximized));
    try testing.expect(!leavesMaximized(tiled, false, maximized) and !leavesMaximized(tiled, true, both));
    try testing.expectEqual(Forced.fullscreen, forced(tiled, true, both));
    try testing.expectEqual(Forced.maximized, forced(TestLayout.maximized, true, plain));
    try testing.expectEqual(Forced.none, forced(TestLayout.maximized, false, plain));
    try testing.expect(restores(tiled, plain) and !restores(tiled, maximized) and !restores(TestLayout.maximized, plain));
    try testing.expect(!restores(tiled, .{ .minimized = true, .fullscreen = false, .maximized = false }));
}

test "a restored size meets limits the client set since" {
    try testing.expectEqual(@as(i32, 300), restoredSize(200, 200, .{ .min_width = 300, .max_height = 150 }).width);
    try testing.expectEqual(@as(i32, 150), restoredSize(200, 200, .{ .min_width = 300, .max_height = 150 }).height);
    // A contradictory client keeps its maximum.
    try testing.expectEqual(@as(i32, 50), restoredSize(200, 200, .{ .min_width = 300, .max_width = 50 }).width);
}
