//! Renderer-independent half/quarter tile model and key transitions.
const std = @import("std");

/// Shared logical-pixel threshold for dragging out of a fixed placement.
pub const unsnap_px = 12;

pub const Tile = enum { left, right, top_left, top_right, bottom_left, bottom_right };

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
