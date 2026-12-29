//! Read-only target selection on an arranged strip. The host owns focus,
//! removal, insertion and layout transactions.
const std = @import("std");
const scroll = @import("scroll_layout.zig");

// The move removes `moving_key` before insertion, so it cannot anchor either drop.
pub fn snapDrop(strip: *const scroll.Strip, moving_key: scroll.Key, tile: @import("snap_model.zig").Tile) struct { column: scroll.Drop, join: ?scroll.Drop } {
    const left = tile == .left or tile == .top_left or tile == .bottom_left;
    const top = tile == .top_left or tile == .top_right;
    const quarter = tile != .left and tile != .right;
    const horizontal = strip.direction == .horizontal;
    const before = if (horizontal or !quarter) left else top;
    const above = if (horizontal) top else left;
    const box = strip.viewport;
    const axes = scroll.Axes.of(strip.direction);
    const main_quarter: i64 = if (before) 1 else 3;
    const cross_quarter: i64 = if (above) 1 else 3;
    const target_main = @as(i64, axes.main(box)) * 4 + @as(i64, axes.mainLen(box)) * main_quarter;
    const across = @as(i64, axes.cross(box)) * 4 + @as(i64, axes.crossLen(box)) * cross_quarter;

    var anchor: ?scroll.Key = null;
    var best_main: u64 = std.math.maxInt(u64);
    var best_cross: u64 = std.math.maxInt(u64);
    for (strip.columns.items) |column| {
        for (column.cells.items) |cell| {
            if (!cell.member.active or cell.member.cover != .none or std.meta.eql(cell.member.key, moving_key)) continue;
            const rect = cell.rect orelse continue;
            const main = @as(i64, axes.main(rect));
            const end = main + axes.mainLen(rect);
            const start_view = @as(i64, axes.main(box));
            if (end <= start_view or main >= start_view + axes.mainLen(box)) continue;
            // Both halves use the first visible column. The right half inserts after it.
            if (!quarter) return .{
                .column = .{ .column = .{ .anchor = cell.member.key, .side = if (left) .before else .after } },
                .join = null,
            };
            const main_distance = @abs(main * 4 + @max(0, axes.mainLen(rect)) * @as(i64, 2) - target_main);
            const cross_distance = @abs(@as(i64, axes.cross(rect)) * 4 + @as(i64, axes.crossLen(rect)) * 2 - across);
            if (main_distance > best_main or (main_distance == best_main and cross_distance >= best_cross)) continue;
            best_main = main_distance;
            best_cross = cross_distance;
            anchor = cell.member.key;
        }
    }
    return .{
        .column = .{ .column = .{ .anchor = anchor, .side = if (before) .before else .after } },
        .join = if (quarter) if (anchor) |key| .{ .join = .{ .anchor = key, .side = if (above) .before else .after } } else null else null,
    };
}

pub const Arrow = @import("auto_layout.zig").Direction;

/// An arrow as a strip step. On a vertical strip Up/Down move along it and
/// Left/Right within a row, so each arrow still points where focus goes.
pub fn stepFor(dir: scroll.Direction, arrow: Arrow) scroll.Step {
    if (along(dir, arrow.axis() == .horizontal))
        return if (arrow.backward()) .previous_column else .next_column;
    return if (arrow.backward()) .previous_member else .next_member;
}

/// A keyboard action on a strip.
pub const Action = union(enum) {
    swap: Arrow,
    resize: Arrow,
    consume: scroll.Side,
    /// The next of these column widths.
    cycle_width: []const f64,
};

/// Changes the strip as asked for the member `key`; the host then arranges it
/// again. False if there is nothing on that side.
pub fn act(strip: *scroll.Strip, a: std.mem.Allocator, key: scroll.Key, action: Action) !bool {
    switch (action) {
        .swap => |arrow| {
            const side: scroll.Side = if (arrow.backward()) .before else .after;
            return if (along(strip.direction, arrow.axis() == .horizontal)) strip.moveColumn(key, side) else strip.moveInColumn(key, side);
        },
        .resize => |arrow| {
            if (along(strip.direction, arrow.axis() == .horizontal))
                strip.stepWidth(key, arrow.stepPixels())
            else
                strip.stepWeight(key, arrow.stepPixels());
        },
        .consume => |side| return strip.consume(a, key, side),
        .cycle_width => |widths| strip.cycleWidth(key, widths),
    }
    return true;
}

/// Whether a horizontal (Left/Right) or vertical arrow acts along the strip.
pub const Arrival = struct { strip: scroll.Strip, rect: scroll.Box };

/// A private copy of `target` with `member` moved to `place`, for a drop and
/// its preview. Null when that changes nothing, or the column it joins cannot
/// take it. `width` is that of a column of its own.
pub fn arrive(a: std.mem.Allocator, target: *const scroll.Strip, member: scroll.Member, place: scroll.Drop, width: f64) !?Arrival {
    var copy = try target.clone(a);
    var keep = false;
    defer if (!keep) copy.deinit(a);
    copy.remove(a, member.key);
    var moved = member;
    moved.anchor = null;
    if (!try copy.insertDrop(a, moved, place, width)) return null;
    try copy.rearrange(a);
    if (copy.eql(target)) return null;
    const at = copy.locate(member.key) orelse return null;
    switch (place) {
        .join => |j| if ((copy.locate(j.anchor) orelse return null).column != at.column) return null,
        .column => {},
    }
    const rect = copy.rectangle(member.key) orelse return null;
    keep = true;
    return .{ .strip = copy, .rect = rect };
}

/// As `arrive`, into the column of an existing window, which must keep every
/// member it has.
pub fn arriveJoin(a: std.mem.Allocator, target: *const scroll.Strip, member: scroll.Member, join: scroll.Drop, width: f64) !?Arrival {
    const original = target.locate(join.join.anchor) orelse return null;
    var arrival = (try arrive(a, target, member, join, width)) orelse return null;
    const column = arrival.strip.locate(member.key).?.column;
    for (target.columns.items[original.column].cells.items) |cell| {
        if ((arrival.strip.locate(cell.member.key) orelse break).column != column) break;
    } else return arrival;
    arrival.strip.deinit(a);
    return null;
}

/// A snap to `tile`: a quarter joins the nearest window in view, or else gets
/// a column there, as a half does.
pub fn arriveSnap(a: std.mem.Allocator, target: *const scroll.Strip, member: scroll.Member, tile: @import("snap_model.zig").Tile, width: f64) !?Arrival {
    if (target.viewport.width <= 0 or target.viewport.height <= 0) return null;
    if (@import("tiling_membership.zig").conflicting(member)) return null;
    const drops = snapDrop(target, member.key, tile);
    if (drops.join) |join| if (try arriveJoin(a, target, member, join, width)) |arrival| return arrival;
    return arrive(a, target, member, drops.column, width);
}

/// Where the arrival shows once the view has scrolled to it.
pub fn landing(arrival: *const Arrival, key: scroll.Key, center: scroll.Center) scroll.Box {
    const strip = &arrival.strip;
    const shift: i32 = @as(i32, @intFromFloat(@round(strip.view))) - @as(i32, @intFromFloat(@round(strip.revealView(key, center))));
    var rect = arrival.rect;
    if (strip.direction == .horizontal) rect.x += shift else rect.y += shift;
    return rect;
}

/// A window alone in its column keeps that column's width.
pub fn arrivalWidth(source: ?*const scroll.Strip, key: scroll.Key, default: f64) f64 {
    const strip = source orelse return default;
    return if (strip.columnCount(key) == 1) strip.widthOf(key) orelse default else default;
}

pub fn along(dir: scroll.Direction, horizontal_arrow: bool) bool {
    return horizontal_arrow == (dir == .horizontal);
}

test "arrows follow the strip's axis" {
    try std.testing.expectEqual(scroll.Step.next_column, stepFor(.horizontal, .right));
    try std.testing.expectEqual(scroll.Step.previous_member, stepFor(.horizontal, .up));
    try std.testing.expectEqual(scroll.Step.next_column, stepFor(.vertical, .down));
    try std.testing.expectEqual(scroll.Step.previous_member, stepFor(.vertical, .left));
    try std.testing.expect(along(.horizontal, true) and !along(.horizontal, false));
    try std.testing.expect(along(.vertical, false) and !along(.vertical, true));
}

test "a half snap can unstack the leading member onto the right" {
    const a = std.testing.allocator;
    const first: scroll.Member = .{ .key = .{ .id = 1 } };
    const departing: scroll.Member = .{ .key = .{ .id = 2 } };
    var strip: scroll.Strip = .{};
    defer strip.deinit(a);

    // The top window B and the lower window A share the left column.
    try strip.insertColumn(a, departing, 0, 0.5);
    try std.testing.expect(try strip.insertDrop(a, first, .{ .join = .{
        .anchor = departing.key,
        .side = .after,
    } }, 0.5));
    strip.arrange(.{ .x = 0, .y = 0, .width = 1280, .height = 672 }, 8, .horizontal);

    const target = snapDrop(&strip, departing.key, .right);
    const mirror = snapDrop(&strip, departing.key, .left);
    try std.testing.expectEqual(first.key, target.column.column.anchor.?);
    try std.testing.expectEqual(first.key, mirror.column.column.anchor.?);
    try std.testing.expectEqual(scroll.Side.before, mirror.column.column.side);
    const quarter = snapDrop(&strip, departing.key, .bottom_left);
    try std.testing.expectEqual(first.key, quarter.join.?.join.anchor);
    strip.remove(a, departing.key);
    try std.testing.expect(try strip.insertDrop(a, departing, target.column, 0.5));
    try strip.rearrange(a);
    try std.testing.expectEqual(@as(usize, 0), strip.locate(first.key).?.column);
    try std.testing.expectEqual(@as(usize, 1), strip.locate(departing.key).?.column);
    try std.testing.expectEqual(strip.rectangle(first.key).?.height, strip.rectangle(departing.key).?.height);
}

test "vertical quarters choose the row first and split across it" {
    const a = std.testing.allocator;
    var strip: scroll.Strip = .{};
    defer strip.deinit(a);
    try strip.insertColumn(a, .{ .key = .{ .id = 1 } }, 0, 0.5);
    try strip.insertColumn(a, .{ .key = .{ .id = 2 } }, 1, 0.5);
    strip.arrange(.{ .x = -900, .y = 31, .width = 900, .height = 1200 }, 8, .vertical);
    const right = snapDrop(&strip, .{ .id = 3 }, .bottom_right);
    try std.testing.expectEqual(@as(u64, 2), right.join.?.join.anchor.id);
    try std.testing.expectEqual(scroll.Side.after, right.join.?.join.side);
    const left = snapDrop(&strip, .{ .id = 2 }, .bottom_left);
    try std.testing.expectEqual(@as(u64, 1), left.join.?.join.anchor.id);
    try std.testing.expectEqual(scroll.Side.before, left.join.?.join.side);
}
