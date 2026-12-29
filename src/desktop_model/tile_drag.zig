//! Divider and tile-drag decisions over the split tree and scrolling strip.
//! Hosts own the grab, pointer mapping, membership, undo and reflow. A held
//! edge keeps its press-time sizes, so motion never accumulates rounding.
//! Strips are passed in: their model is not part of this module yet.
const std = @import("std");
const Allocator = std.mem.Allocator;
const auto = @import("auto_layout.zig");
const geometry = @import("geometry.zig");
const Edges = geometry.Edges;
const Rect = geometry.Rect;

pub const Kind = enum { move, resize };

/// Which way a held divider can travel, for the pointer shape.
pub const Travel = struct {
    sideways: bool,
    upright: bool,

    pub fn cursorName(self: Travel) [*:0]const u8 {
        return if (self.sideways and self.upright) "se-resize" else if (self.sideways) "e-resize" else "s-resize";
    }
};

/// Small motion stays a click on either axis.
pub fn passes(dx: f64, dy: f64, threshold: f64) bool {
    return !(@abs(dx) < threshold and @abs(dy) < threshold);
}

/// The dividers a corner or edge press holds, as they were at the press.
pub const Splits = struct {
    horizontal: ?auto.Split = null,
    vertical: ?auto.Split = null,

    /// Null when no held edge has a divider: the press moves nothing.
    pub fn hold(tree: *const auto.Tree, key: auto.Key, edges: Edges) ?Splits {
        var held: Splits = .{};
        if (edges.left or edges.right) held.horizontal = tree.splitFor(key, .horizontal);
        if (edges.top or edges.bottom) held.vertical = tree.splitFor(key, .vertical);
        return if (held.horizontal == null and held.vertical == null) null else held;
    }

    /// `dx` and `dy` are the whole motion since the press.
    pub fn drag(self: Splits, tree: *auto.Tree, key: auto.Key, dx: f64, dy: f64) void {
        if (self.horizontal) |split| _ = tree.moveDivider(key, split, dx);
        if (self.vertical) |split| _ = tree.moveDivider(key, split, dy);
    }

    pub fn travel(self: Splits) Travel {
        return .{ .sideways = self.horizontal != null, .upright = self.vertical != null };
    }
};

/// Whole pixels along the strip and across it.
pub const StripDelta = struct {
    along: i32,
    across: i32,

    pub fn from(horizontal: bool, dx: f64, dy: f64) StripDelta {
        return .{
            .along = @intFromFloat(@round(if (horizontal) dx else dy)),
            .across = @intFromFloat(@round(if (horizontal) dy else dx)),
        };
    }
};

/// The edges of a strip member a press holds: along the strip (its column's
/// width) and across it (its height within the column).
pub const StripEdges = struct {
    pub const Side = enum { before, after };

    main: ?Side = null,
    cross: ?Side = null,
    main_size: i32 = 0,
    cross_size: i32 = 0,
    view: f64 = 0,

    /// A member alone in its column has no neighbor to trade height with.
    pub fn hold(strip: anytype, key: auto.Key, edges: Edges) ?StripEdges {
        const rect = strip.rectangle(key) orelse return null;
        const horizontal = strip.direction == .horizontal;
        var held: StripEdges = .{ .view = strip.view, .main_size = strip.columnSize(key) orelse return null };
        const lead_main = if (horizontal) edges.left else edges.top;
        const trail_main = if (horizontal) edges.right else edges.bottom;
        const lead_cross = if (horizontal) edges.top else edges.left;
        const trail_cross = if (horizontal) edges.bottom else edges.right;
        if (lead_main or trail_main) held.main = if (lead_main) .before else .after;
        if ((lead_cross or trail_cross) and strip.columnCount(key) > 1) held.cross = if (lead_cross) .before else .after;
        held.cross_size = if (horizontal) rect.height else rect.width;
        return if (held.main == null and held.cross == null) null else held;
    }

    /// From the leading edge, the view moves too, so the trailing edge stays
    /// in place on screen.
    pub fn drag(self: StripEdges, strip: anytype, key: auto.Key, delta: StripDelta) void {
        if (self.main) |edge| {
            const size = @max(1, self.main_size + if (edge == .after) delta.along else -delta.along);
            strip.setWidthPixels(key, size);
            if (edge == .before) strip.view = @max(0, self.view + @as(f64, @floatFromInt(size - self.main_size)));
        }
        if (self.cross) |edge| strip.setCrossSize(key, self.cross_size + if (edge == .after) delta.across else -delta.across);
    }

    pub fn travel(self: StripEdges, horizontal: bool) Travel {
        const main = self.main != null;
        const cross = self.cross != null;
        return if (horizontal) .{ .sideways = main, .upright = cross } else .{ .sideways = cross, .upright = main };
    }
};

/// The tile nearest to the pointer. At equal distance the older window wins.
pub fn Nearest(comptime Window: type, comptime Order: type) type {
    return struct {
        window: ?Window = null,
        order: Order = 0,
        distance: f64 = std.math.inf(f64),

        pub fn consider(self: *@This(), window: Window, order: Order, box: Rect, x: f64, y: f64) void {
            const dx = @max(0, @max(float(box.x) - x, x - float(box.right())));
            const dy = @max(0, @max(float(box.y) - y, y - float(box.bottom())));
            const squared = dx * dx + dy * dy;
            if (squared < self.distance or (squared == self.distance and self.window != null and order < self.order))
                self.* = .{ .window = window, .order = order, .distance = squared };
        }
    };
}

pub const Split = struct { axis: auto.Axis, before: bool };

/// Which half of `box` the pointer is nearer to, relative to the box's shape.
/// A diagonal belongs to the horizontal split.
pub fn sideOf(box: Rect, x: f64, y: f64) Split {
    const dx = (x - float(box.x)) / float(@max(1, box.width)) - 0.5;
    const dy = (y - float(box.y)) / float(@max(1, box.height)) - 0.5;
    const horizontal = @abs(dx) >= @abs(dy);
    return .{ .axis = if (horizontal) .horizontal else .vertical, .before = if (horizontal) dx < 0 else dy < 0 };
}

pub const Arrival = struct { tree: auto.Tree, rect: Rect };

/// A private copy of `target` with `member` moved to `at`, or appended. Null
/// when the anchor is gone or the member gets no tile. The host still has to
/// refuse a copy that leaves one of its other tiles without a rectangle.
pub fn arrive(allocator: Allocator, target: *const auto.Tree, member: auto.Member, at: ?auto.Placement, usable: Rect, gap: u32) !?Arrival {
    var copy = try target.clone(allocator);
    var keep = false;
    defer if (!keep) copy.deinit(allocator);
    copy.remove(allocator, member.key);
    if (at) |place| {
        if (!copy.contains(place.anchor)) return null;
        try copy.insertAt(allocator, member, place);
    } else try copy.insert(allocator, member, null, .horizontal);
    try copy.arrangeExisting(allocator, usable, gap);
    const rect = copy.rectangle(member.key) orelse return null;
    keep = true;
    return .{ .tree = copy, .rect = rect };
}

/// On a workspace without tiles the frame hangs from the pointer by the
/// middle of its title, inside the usable area.
pub fn floatingRect(x: f64, y: f64, width: i32, height: i32, title: i32, usable: anytype) Rect {
    return .{
        .x = std.math.clamp(@as(i32, @intFromFloat(x)) - @divTrunc(width, 2), usable.x, usable.x + @max(0, usable.width - width)),
        .y = std.math.clamp(@as(i32, @intFromFloat(y)) - @divTrunc(title, 2), usable.y, usable.y + @max(0, usable.height - height)),
        .width = width,
        .height = height,
    };
}

/// The last motion and the release can share an input batch. Only a divider
/// between tiles needs its queued layout before the grab ends.
pub fn flushesBeforeRelease(kind: Kind, moved: bool, on_strip: bool, seam: bool) bool {
    return moved and (seam or (!on_strip and kind == .resize));
}

fn float(value: anytype) f64 {
    return @floatFromInt(value);
}

const testing = std.testing;
const screen: Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 600 };

test "a corner holds both dividers and an edge without one holds nothing" {
    const a = testing.allocator;
    const keys = [_]auto.Key{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } };
    var tree: auto.Tree = .{};
    defer tree.deinit(a);
    try tree.insert(a, .{ .key = keys[0] }, null, .horizontal);
    try tree.insert(a, .{ .key = keys[1] }, null, .horizontal);
    try tree.arrangeExisting(a, screen, 0);
    try testing.expect(Splits.hold(&tree, keys[0], .{ .top = true }) == null);
    try testing.expect(Splits.hold(&tree, .{ .id = 9 }, .{ .right = true }) == null);
    try tree.insert(a, .{ .key = keys[2], .min_height = 200 }, keys[1], .vertical);
    try tree.arrangeExisting(a, screen, 0);
    const corner = Splits.hold(&tree, keys[1], .{ .left = true, .bottom = true }).?;
    try testing.expectEqualStrings("se-resize", std.mem.span(corner.travel().cursorName()));
    // The press-time ratio is the origin of every step, in both directions.
    for ([_]f64{ 40, -60, 40 }) |step| {
        corner.drag(&tree, keys[1], step, step);
        try tree.arrangeExisting(a, screen, 0);
        try testing.expectEqual(@as(i32, 500) + @as(i32, @intFromFloat(step)), tree.rectangle(keys[1]).?.x);
        try testing.expectEqual(@as(i32, 300) + @as(i32, @intFromFloat(step)), tree.rectangle(keys[1]).?.height);
    }
    corner.drag(&tree, keys[1], 0, 250);
    try tree.arrangeExisting(a, screen, 0);
    try testing.expectEqual(@as(i32, 200), tree.rectangle(keys[2]).?.height);
    // A closed window leaves nothing to move.
    tree.remove(a, keys[1]);
    corner.drag(&tree, keys[1], 90, 90);
}

test "a leading strip edge resizes before moving the view, then trades height" {
    const Strip = struct {
        direction: enum { horizontal, vertical },
        view: f64 = 120,
        members: usize = 2,
        calls: [2]struct { name: u8, value: i32, view: f64 } = undefined,
        count: usize = 0,

        fn rectangle(_: *const @This(), key: auto.Key) ?Rect {
            return if (key.id == 1) .{ .x = 0, .y = 0, .width = 300, .height = 200 } else null;
        }
        fn columnSize(_: *const @This(), _: auto.Key) ?i32 {
            return 320;
        }
        fn columnCount(self: *const @This(), _: auto.Key) usize {
            return self.members;
        }
        fn setWidthPixels(self: *@This(), _: auto.Key, value: i32) void {
            self.calls[self.count] = .{ .name = 'w', .value = value, .view = self.view };
            self.count += 1;
        }
        fn setCrossSize(self: *@This(), _: auto.Key, value: i32) void {
            self.calls[self.count] = .{ .name = 'h', .value = value, .view = self.view };
            self.count += 1;
        }
    };
    var strip: Strip = .{ .direction = .horizontal };
    try testing.expect(StripEdges.hold(&strip, .{ .id = 2 }, .{ .left = true }) == null);
    const held = StripEdges.hold(&strip, .{ .id = 1 }, .{ .left = true, .top = true }).?;
    held.drag(&strip, .{ .id = 1 }, .from(true, -50.4, 30));
    try testing.expectEqual(@as(usize, 2), strip.count);
    try testing.expect(strip.calls[0].name == 'w' and strip.calls[0].value == 370 and strip.calls[0].view == 120);
    try testing.expect(strip.calls[1].name == 'h' and strip.calls[1].value == 170 and strip.calls[1].view == 170);
    strip.members = 1;
    try testing.expect(StripEdges.hold(&strip, .{ .id = 1 }, .{ .bottom = true }) == null);
    strip.direction = .vertical;
    const down = StripEdges.hold(&strip, .{ .id = 1 }, .{ .bottom = true }).?;
    try testing.expectEqualStrings("s-resize", std.mem.span(down.travel(false).cursorName()));
}

test "a drop picks the older of two equal tiles and refuses stale anchors and tight tiles" {
    const a = testing.allocator;
    var nearest: Nearest(u8, u64) = .{};
    nearest.consider('b', 7, .{ .x = 100, .y = 0, .width = 100, .height = 100 }, 50, 50);
    nearest.consider('a', 3, .{ .x = -100, .y = 0, .width = 100, .height = 100 }, 50, 50);
    nearest.consider('c', 1, .{ .x = 101, .y = 0, .width = 100, .height = 100 }, 50, 50);
    try testing.expectEqual(@as(?u8, 'a'), nearest.window);
    const box: Rect = .{ .x = 10, .y = 20, .width = 200, .height = 100 };
    try testing.expectEqual(Split{ .axis = .horizontal, .before = true }, sideOf(box, 10, 20));
    try testing.expectEqual(Split{ .axis = .horizontal, .before = false }, sideOf(box, 110, 70));
    try testing.expectEqual(Split{ .axis = .vertical, .before = false }, sideOf(box, 110, 119));

    var tree: auto.Tree = .{};
    defer tree.deinit(a);
    try tree.insert(a, .{ .key = .{ .id = 1 }, .min_width = 700 }, null, .horizontal);
    try tree.arrangeExisting(a, screen, 0);
    const at: auto.Placement = .{ .anchor = .{ .id = 1 }, .axis = .horizontal, .before = true };
    var fits = (try arrive(a, &tree, .{ .key = .{ .id = 2 }, .min_width = 300 }, at, screen, 0)).?;
    defer fits.tree.deinit(a);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 300, .height = 600 }, fits.rect);
    try testing.expect(try arrive(a, &tree, .{ .key = .{ .id = 2 }, .min_width = 301 }, at, screen, 0) == null);
    try testing.expect(try arrive(a, &tree, .{ .key = .{ .id = 1 } }, at, screen, 0) == null);
    try testing.expect(tree.contains(.{ .id = 1 }) and !tree.contains(.{ .id = 2 }));
}

test "only a moved divider needs its layout before release" {
    try testing.expect(flushesBeforeRelease(.resize, true, false, false) and flushesBeforeRelease(.resize, true, true, true));
    try testing.expect(!flushesBeforeRelease(.resize, true, true, false) and !flushesBeforeRelease(.move, true, false, false) and !flushesBeforeRelease(.resize, false, false, false));
    try testing.expect(!passes(11.9, -11.9, 12) and passes(0, -12, 12));
}
