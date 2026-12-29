//! Renderer-independent edge targets, half/quarter tile model and key transitions.
const std = @import("std");

/// Shared logical-pixel threshold for dragging out of a fixed placement.
/// Two titlebar presses this close, in time and place, are a double-click.
pub const double_click_ms = 400;
pub const double_click_px = 6;

pub const unsnap_px = 12;
/// A press that travels less is a click.
pub const click_slop_px = 5;

pub const Tile = enum { left, right, top_left, top_right, bottom_left, bottom_right };

pub fn tiledEdges(comptime Edges: type, tile: Tile) Edges {
    return switch (tile) {
        .left => .{ .top = true, .bottom = true, .left = true },
        .right => .{ .top = true, .bottom = true, .right = true },
        .top_left => .{ .top = true, .left = true },
        .top_right => .{ .top = true, .right = true },
        .bottom_left => .{ .bottom = true, .left = true },
        .bottom_right => .{ .bottom = true, .right = true },
    };
}

/// What releasing a dragged window at the pointer does.
pub const Target = union(enum) {
    maximize,
    tile: Tile,
};

/// Output edges the pointer can't cross into another output.
pub const OpenEdges = struct {
    left: bool = true,
    right: bool = true,
    top: bool = true,
    bottom: bool = true,
};

/// The pointer snaps within this many layout px of an open output edge.
pub const edge_px = 2;
/// Length along an edge, from each output corner, that selects a quarter.
pub fn cornerLength(output: anytype) i32 {
    return std.math.clamp(@divTrunc(@min(output.width, output.height), 6), 16, 96);
}

/// The snap zone under layout point (x, y) on `output`, or null away from
/// the open edges. The caller selects the containing output. Left/right
/// edges tile halves, the top edge maximizes, and the ends of each edge
/// select quarters (the bottom edge only has those:
/// the taskbar sits along it).
pub fn targetAt(x: f64, y: f64, output: anytype, usable: @TypeOf(output), open: OpenEdges) ?Target {
    if (output.width <= 0 or output.height <= 0) return null;
    const ox: f64 = @floatFromInt(output.x);
    const oy: f64 = @floatFromInt(output.y);
    const ow: f64 = @floatFromInt(output.width);
    const oh: f64 = @floatFromInt(output.height);
    const edge: f64 = edge_px;
    const corner: f64 = @floatFromInt(cornerLength(output));
    const usable_top: f64 = @floatFromInt(usable.y);
    const usable_bottom: f64 = @floatFromInt(usable.y + usable.height);

    const at_left = open.left and x < ox + edge;
    const at_right = open.right and x >= ox + ow - edge;
    if (at_left or at_right) {
        if (y < usable_top + corner) return .{ .tile = if (at_left) .top_left else .top_right };
        if (y >= usable_bottom - corner) return .{ .tile = if (at_left) .bottom_left else .bottom_right };
        return .{ .tile = if (at_left) .left else .right };
    }
    const near_left = x < ox + corner;
    const near_right = x >= ox + ow - corner;
    if (open.top and y < oy + edge) {
        if (near_left) return .{ .tile = .top_left };
        if (near_right) return .{ .tile = .top_right };
        return .maximize;
    }
    if (open.bottom and y >= oy + oh - edge) {
        if (near_left) return .{ .tile = .bottom_left };
        if (near_right) return .{ .tile = .bottom_right };
    }
    return null;
}

/// A seam is open only where the pointer cannot cross to another live output.
/// The host supplies its existing layout lookup, so disabled outputs are not
/// reinterpreted and mixed-scale coordinates remain logical, not physical.
pub fn openEdgesAt(output: anytype, x: f64, y: f64, context: anytype, comptime contains: anytype) OpenEdges {
    const left: f64 = @floatFromInt(output.x);
    const top: f64 = @floatFromInt(output.y);
    const right = left + @as(f64, @floatFromInt(output.width));
    const bottom = top + @as(f64, @floatFromInt(output.height));
    return .{
        .left = !contains(context, left - 1, y),
        .right = !contains(context, right, y),
        .top = !contains(context, x, top - 1),
        .bottom = !contains(context, x, bottom),
    };
}

pub fn targetRect(comptime Box: type, usable: Box, target: Target, gap: u32) Box {
    return switch (target) {
        .maximize => usable,
        .tile => |tile| tileRect(Box, usable, tile, gap),
    };
}

pub const Layout = union(enum) {
    floating,
    maximized,
    tiled: Tile,
    automatic,

    pub fn eql(first: Layout, second: Layout) bool {
        return std.meta.eql(first, second);
    }
};

pub fn tileRect(comptime Box: type, usable: Box, tile: Tile, gap: u32) Box {
    const limit = @divTrunc(@max(0, @min(usable.width, usable.height) - 2), 3);
    const spacing: i32 = @min(@as(i32, @intCast(@min(gap, std.math.maxInt(i32)))), limit);
    const inner_w = usable.width - 3 * spacing;
    const inner_h = usable.height - 3 * spacing;
    const left_w = @divTrunc(inner_w, 2);
    const top_h = @divTrunc(inner_h, 2);

    const left_x = usable.x + spacing;
    const right_x = left_x + left_w + spacing;
    const top_y = usable.y + spacing;
    const bottom_y = top_y + top_h + spacing;
    const full_h = usable.height - 2 * spacing;
    const right_w = inner_w - left_w;
    const bottom_h = inner_h - top_h;

    return switch (tile) {
        .left => .{ .x = left_x, .y = top_y, .width = left_w, .height = full_h },
        .right => .{ .x = right_x, .y = top_y, .width = right_w, .height = full_h },
        .top_left => .{ .x = left_x, .y = top_y, .width = left_w, .height = top_h },
        .top_right => .{ .x = right_x, .y = top_y, .width = right_w, .height = top_h },
        .bottom_left => .{ .x = left_x, .y = bottom_y, .width = left_w, .height = bottom_h },
        .bottom_right => .{ .x = right_x, .y = bottom_y, .width = right_w, .height = bottom_h },
    };
}

pub fn landsIn(comptime Box: type, rect: Box, area: Box, tile: Tile) bool {
    const center_x = 2 * @as(i64, rect.x) + rect.width;
    const center_y = 2 * @as(i64, rect.y) + rect.height;
    const middle_x = 2 * @as(i64, area.x) + area.width;
    const middle_y = 2 * @as(i64, area.y) + area.height;
    const horizontal = switch (tile) {
        .left, .top_left, .bottom_left => center_x < middle_x,
        .right, .top_right, .bottom_right => center_x > middle_x,
    };
    const vertical = switch (tile) {
        .left, .right => true,
        .top_left, .top_right => center_y < middle_y,
        .bottom_left, .bottom_right => center_y > middle_y,
    };
    return horizontal and vertical;
}

pub const Direction = enum { left, right, up, down };

/// Super+Shift+arrow: the layout one step in `dir`. Opposite halves and
/// maximize pass through floating; up/down split a half into its quarters and
/// join quarters back into halves.
pub fn step(layout: Layout, dir: Direction) Layout {
    return switch (layout) {
        .floating, .automatic => switch (dir) {
            .left => .{ .tiled = .left },
            .right => .{ .tiled = .right },
            .up => .maximized,
            .down => .floating,
        },
        .maximized => switch (dir) {
            .left => .{ .tiled = .left },
            .right => .{ .tiled = .right },
            .up => .maximized,
            .down => .floating,
        },
        .tiled => |tile| switch (tile) {
            .left => switch (dir) {
                .left => layout,
                .right => .floating,
                .up => .{ .tiled = .top_left },
                .down => .{ .tiled = .bottom_left },
            },
            .right => switch (dir) {
                .left => .floating,
                .right => layout,
                .up => .{ .tiled = .top_right },
                .down => .{ .tiled = .bottom_right },
            },
            .top_left => switch (dir) {
                .left => layout,
                .right => .{ .tiled = .top_right },
                .up => .maximized,
                .down => .{ .tiled = .left },
            },
            .top_right => switch (dir) {
                .left => .{ .tiled = .top_left },
                .right => layout,
                .up => .maximized,
                .down => .{ .tiled = .right },
            },
            .bottom_left => switch (dir) {
                .left => layout,
                .right => .{ .tiled = .bottom_right },
                .up => .{ .tiled = .left },
                .down => .floating,
            },
            .bottom_right => switch (dir) {
                .left => .{ .tiled = .bottom_left },
                .right => layout,
                .up => .{ .tiled = .right },
                .down => .floating,
            },
        },
    };
}

/// Ordinary stacking window navigation. A candidate on the wrong side
/// cannot receive focus; cross-axis travel is penalized twice.
pub fn directionalScore(dx: i64, dy: i64, direction: Direction) ?u128 {
    const on_axis = switch (direction) {
        .left => dx < 0,
        .right => dx > 0,
        .up => dy < 0,
        .down => dy > 0,
    };
    if (!on_axis) return null;
    const primary = switch (direction) {
        .left, .right => @abs(dx),
        .up, .down => @abs(dy),
    };
    const secondary = switch (direction) {
        .left, .right => @abs(dy),
        .up, .down => @abs(dx),
    };
    return @as(u128, primary) + 2 * @as(u128, secondary);
}

test "shared snap model partitions uneven work areas and repeats keyboard steps" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const work: Box = .{ .x = 5, .y = 8, .width = 1001, .height = 701 };
    const left = tileRect(Box, work, .left, 7);
    const right = tileRect(Box, work, .right, 7);
    try t.expectEqual(@as(i32, 7), right.x - (left.x + left.width));
    try t.expectEqual(work.x + work.width - 7, right.x + right.width);
    const top = tileRect(Box, work, .top_left, 7);
    const bottom = tileRect(Box, work, .bottom_left, 7);
    try t.expectEqual(@as(i32, 7), bottom.y - (top.y + top.height));
    try t.expect(landsIn(Box, top, work, .top_left));
    var state: Layout = .floating;
    state = step(state, .left);
    try t.expect(state.eql(.{ .tiled = .left }));
    state = step(state, .up);
    try t.expect(state.eql(.{ .tiled = .top_left }));
    state = step(state, .down);
    try t.expect(state.eql(.{ .tiled = .left }));
    state = step(state, .right);
    try t.expect(state.eql(.floating));
    try t.expectEqual(@as(?u128, 20), directionalScore(10, 5, .right));
    try t.expect(directionalScore(-10, 5, .right) == null);
    try t.expect(directionalScore(std.math.minInt(i64), std.math.maxInt(i64), .left).? > std.math.maxInt(u64));
    const far: Box = .{ .x = std.math.maxInt(i32) - 200, .y = std.math.minInt(i32) + 500, .width = 200, .height = 200 };
    try t.expect(landsIn(Box, tileRect(Box, far, .bottom_right, 0), far, .bottom_right));
}

test "shared snap model keeps classic edge and corner rules" {
    const t = std.testing;
    const Box = struct { x: i32 = 0, y: i32 = 0, width: i32, height: i32 };
    const screen: Box = .{ .width = 1280, .height = 720 };
    const work: Box = .{ .y = 24, .width = 1280, .height = 648 };
    const cases = [_]struct { x: f64, y: f64, target: ?Target }{
        .{ .x = 0, .y = 360, .target = .{ .tile = .left } },
        .{ .x = 1279.9, .y = 360, .target = .{ .tile = .right } },
        .{ .x = 640, .y = 0, .target = .maximize },
        .{ .x = 0, .y = 10, .target = .{ .tile = .top_left } },
        .{ .x = 1275, .y = 0, .target = .{ .tile = .top_right } },
        .{ .x = 0, .y = 700, .target = .{ .tile = .bottom_left } },
        .{ .x = 1279, .y = 719, .target = .{ .tile = .bottom_right } },
        .{ .x = 640, .y = 719, .target = null },
        .{ .x = 640, .y = 360, .target = null },
        .{ .x = 2, .y = 360, .target = null },
        .{ .x = 1.99, .y = 360, .target = .{ .tile = .left } },
        // Side corners follow the usable strip, not just the physical edge.
        .{ .x = 0, .y = 119.99, .target = .{ .tile = .top_left } },
        .{ .x = 0, .y = 120, .target = .{ .tile = .left } },
        .{ .x = 0, .y = 576, .target = .{ .tile = .bottom_left } },
    };
    for (cases) |case| try t.expectEqualDeep(case.target, targetAt(case.x, case.y, screen, work, .{}));
    try t.expectEqualDeep(@as(?Target, null), targetAt(0, 360, screen, work, .{ .left = false }));
    try t.expectEqualDeep(@as(?Target, null), targetAt(640, 0, screen, work, .{ .top = false }));
    try t.expectEqualDeep(@as(?Target, null), targetAt(20, 719, screen, work, .{ .bottom = false }));
    try t.expectEqual(work, targetRect(Box, work, .maximize, 8));
    try t.expectEqual(tileRect(Box, work, .bottom_right, 8), targetRect(Box, work, .{ .tile = .bottom_right }, 8));
    const tiny: Box = .{ .width = 3, .height = 2 };
    try t.expectEqual(@as(i32, 16), cornerLength(tiny));
    try t.expectEqualDeep(@as(?Target, .{ .tile = .top_left }), targetAt(1.5, 1, tiny, tiny, .{}));
    try t.expectEqualDeep(@as(?Target, null), targetAt(0, 0, @as(Box, .{ .width = 0, .height = 0 }), @as(Box, .{ .width = 0, .height = 0 }), .{}));
}

test "half and quarter tiles report the matching outer edges" {
    const Edges = struct { left: bool = false, right: bool = false, top: bool = false, bottom: bool = false };
    for ([_]Tile{ .left, .right, .top_left, .top_right, .bottom_left, .bottom_right }) |tile| {
        const edges = tiledEdges(Edges, tile);
        try std.testing.expectEqual(tile == .left or tile == .top_left or tile == .bottom_left, edges.left);
        try std.testing.expectEqual(!edges.left, edges.right);
        try std.testing.expectEqual(tile != .bottom_left and tile != .bottom_right, edges.top);
        try std.testing.expectEqual(tile != .top_left and tile != .top_right, edges.bottom);
    }
}
