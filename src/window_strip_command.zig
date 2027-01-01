//! Resolve the scrolling-specific part of a Border tile command using the
//! same strip choice, fit and arrival policy as Classic.
const std = @import("std");
const scroll = @import("scroll_layout.zig");
const swaps = @import("window_swap_model.zig");
const targets = @import("scroll_targets.zig");
const snap = @import("snap_model.zig");
const commands = @import("window_command_model.zig");

/// `restore_column` and `float` take back the snap that the same slot made.
pub const Action = enum { column, member, join, snap, restore_column, float };
pub const Plan = struct { action: Action, tile: snap.Tile, source: scroll.Key, neighbor: ?scroll.Key = null, last: ?scroll.Key = null, back: ?Back = null };
pub const Back = struct { drop: scroll.Drop, width: f64 };
const Return = @import("scroll_quarter_restore.zig").Return;
pub const Resolution = union(enum) { manual, unavailable, ready: Plan };

/// The same slot again, in the order of Classic's `forSlot`: back to the
/// column the window left, else a swap the slot has now, else floating.
pub fn resolveRepeated(a: std.mem.Allocator, strip: *const scroll.Strip, member: scroll.Member, tile: snap.Tile, column: ?Return, width: f64) Resolution {
    if (column) |saved| {
        const drop = saved.drop(strip, member.key) orelse return .unavailable;
        const plan: Plan = .{ .action = .restore_column, .tile = tile, .source = member.key, .back = .{ .drop = drop, .width = saved.width } };
        var prepared = (arrival(a, strip, member, plan, width) catch return .unavailable) orelse return .unavailable;
        prepared.strip.deinit(a);
        return .{ .ready = plan };
    }
    return resolveSwap(a, strip, member, tile, width) orelse .{ .ready = .{ .action = .float, .tile = tile, .source = member.key } };
}

/// Only the strip commands need geometry. Explicit floating quarters and
/// ordinary screen tiling remain in the host's original command path.
pub fn resolve(a: std.mem.Allocator, strip: *const scroll.Strip, member: scroll.Member, tile: snap.Tile, in_strip: bool, may_snap: bool, float_override: ?bool, center: scroll.Center, width: f64) Resolution {
    if (in_strip) if (resolveSwap(a, strip, member, tile, width)) |result| return result;
    if (!may_snap) return .manual;
    if (!in_strip and commands.screenQuarter(.floating, float_override, tile)) return .manual;
    // At an unclaimed strip position, use Classic's actual snap-arrival and
    // landsIn checks. A failed strip snap is never a different screen snap.
    const drop = targets.snapDrop(strip, member.key, tile);
    const plan: Plan = .{ .action = .snap, .tile = tile, .source = member.key, .neighbor = drop.column.column.anchor };
    var prepared = (arrival(a, strip, member, plan, width) catch return .unavailable) orelse return .unavailable;
    defer prepared.strip.deinit(a);
    if (!snap.landsIn(scroll.Box, targets.landing(&prepared, member.key, center), strip.viewport, tile)) return .unavailable;
    return .{ .ready = plan };
}

/// A neighbor to trade places with or to join. Null: the slot has none.
fn resolveSwap(a: std.mem.Allocator, strip: *const scroll.Strip, member: scroll.Member, tile: snap.Tile, width: f64) ?Resolution {
    if (strip.direction == .horizontal) {
        // The shared swap policy accepts the full nine-slot control enum.
        const Slot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };
        const slot: Slot = switch (tile) {
            .left => .left,
            .right => .right,
            .top_left => .top_left,
            .top_right => .top_right,
            .bottom_left => .bottom_left,
            .bottom_right => .bottom_right,
        };
        const side = swaps.direction(slot) orelse return .unavailable;
        if (swaps.choose(strip, member.key, slot, side)) |choice| {
            const target = switch (choice) {
                .unavailable => return .unavailable,
                .target => |target| target,
            };
            const plan: Plan = .{
                .action = if (target.whole_column) .column else if (target.join_tile != null) .join else .member,
                .tile = tile,
                .source = member.key,
                .neighbor = target.key,
                .last = target.last,
            };
            if (plan.action == .join) {
                if (@import("tiling_membership.zig").conflicting(member)) return .unavailable;
                var prepared = (arrival(a, strip, member, plan, width) catch return .unavailable) orelse return .unavailable;
                prepared.strip.deinit(a);
            } else {
                if (strip.rectangle(target.key) == null or strip.rectangle(target.last) == null) return .unavailable;
                if (plan.action == .member and !strip.canSwapMembers(member.key, target.key)) return .unavailable;
            }
            return .{ .ready = plan };
        }
    }
    return null;
}

/// The shared swap/column primitive is also the execution path. Never
/// treat a claimed but failed operation as a different manual screen tile.
pub fn exchange(strip: *scroll.Strip, plan: Plan) bool {
    return switch (plan.action) {
        .column => strip.moveColumn(plan.source, if (plan.tile == .left) .before else .after),
        .member => strip.swapMembers(plan.source, plan.neighbor orelse return false),
        else => false,
    };
}

pub fn arrival(a: std.mem.Allocator, strip: *const scroll.Strip, member: scroll.Member, plan: Plan, width: f64) !?targets.Arrival {
    return switch (plan.action) {
        .join => targets.arriveJoin(a, strip, member, .{ .join = .{ .anchor = plan.neighbor.?, .side = swaps.joinSide(plan.tile) } }, width),
        .snap => targets.arriveSnap(a, strip, member, plan.tile, width),
        .restore_column => targets.arrive(a, strip, member, plan.back.?.drop, plan.back.?.width),
        else => null,
    };
}

test "the same slot again returns to the column that was left, or floats" {
    const a = std.testing.allocator;
    var strip: scroll.Strip = .{};
    defer strip.deinit(a);
    var members = [_]scroll.Member{ .{ .key = .{ .id = 1 }, .order = 1 }, .{ .key = .{ .id = 2 }, .order = 2 }, .{ .key = .{ .id = 3 }, .order = 3 } };
    try strip.sync(a, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 10, .{});
    const source = members[0];
    const join = resolve(a, &strip, source, .bottom_right, true, true, null, .never, 0.5).ready;
    var joined = (try arrival(a, &strip, source, join, 0.5)).?;
    defer joined.strip.deinit(a);
    const column = Return.fromSnap(&strip, &joined.strip, source.key).?;
    const back = resolveRepeated(a, &joined.strip, source, .bottom_right, column, 0.5);
    try std.testing.expectEqual(Action.restore_column, back.ready.action);
    var restored = (try arrival(a, &joined.strip, source, back.ready, 0.5)).?;
    defer restored.strip.deinit(a);
    try std.testing.expect(restored.strip.eql(&strip));
    // Out of that stack already: refused, not a different command.
    try std.testing.expect(resolveRepeated(a, &strip, source, .bottom_right, column, 0.5) == .unavailable);
    // Snapped in from floating: a neighbor on that side still trades places.
    try std.testing.expectEqual(Action.float, resolveRepeated(a, &strip, source, .left, null, 0.5).ready.action);
    try std.testing.expectEqual(Action.column, resolveRepeated(a, &strip, source, .right, null, 0.5).ready.action);
}

test "Border sides move whole columns, occupied corners exchange members, lone corners join, unavailable never snap" {
    const a = std.testing.allocator;
    var strip: scroll.Strip = .{};
    defer strip.deinit(a);
    var members = [_]scroll.Member{ .{ .key = .{ .id = 1 }, .order = 1 }, .{ .key = .{ .id = 2 }, .order = 2 }, .{ .key = .{ .id = 3 }, .order = 3 } };
    try strip.sync(a, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 10, .{});
    const source = members[0];
    const side = resolve(a, &strip, source, .right, true, true, null, .never, 0.5);
    try std.testing.expect(side == .ready);
    try std.testing.expectEqual(Action.column, side.ready.action);
    try std.testing.expectEqual(@as(u64, 2), side.ready.neighbor.?.id);
    var swapped = try strip.clone(a);
    defer swapped.deinit(a);
    try std.testing.expect(exchange(&swapped, side.ready));
    try std.testing.expect(swapped.locate(source.key).?.column > swapped.locate(members[1].key).?.column);
    const lone = resolve(a, &strip, source, .bottom_right, true, true, null, .never, 0.5);
    try std.testing.expect(lone == .ready);
    try std.testing.expectEqual(Action.join, lone.ready.action);
    var joined = (try arrival(a, &strip, source, lone.ready, 0.5)).?;
    defer joined.strip.deinit(a);
    try std.testing.expectEqual(joined.strip.locate(source.key).?.column, joined.strip.locate(members[1].key).?.column);
    try std.testing.expect(resolve(a, &strip, source, .top_left, true, true, null, .never, 0.5) == .unavailable);
    // A fixed/tall source cannot join without losing an existing neighbor.
    var tall = source;
    tall.min_height = 595;
    try std.testing.expect(resolve(a, &strip, tall, .bottom_right, true, true, null, .never, 0.5) == .unavailable);
    // A third member joins the right column, then the occupied corner from
    // the left column must swap with its named bottom member.
    var stack = (try targets.arriveJoin(a, &strip, members[2], .{ .join = .{ .anchor = members[1].key, .side = .after } }, 0.5)).?;
    defer stack.strip.deinit(a);
    var column_copy = try stack.strip.clone(a);
    defer column_copy.deinit(a);
    const stacked_side = resolve(a, &column_copy, members[1], .left, true, true, null, .never, 0.5);
    try std.testing.expect(stacked_side == .ready and stacked_side.ready.action == .column);
    try std.testing.expect(exchange(&column_copy, stacked_side.ready));
    try std.testing.expectEqual(column_copy.locate(members[1].key).?.column, column_copy.locate(members[2].key).?.column);
    try std.testing.expect(column_copy.locate(members[1].key).?.column < column_copy.locate(source.key).?.column);
    const occupied = resolve(a, &stack.strip, source, .bottom_right, true, true, null, .never, 0.5);
    try std.testing.expect(occupied == .ready);
    try std.testing.expectEqual(Action.member, occupied.ready.action);
    try std.testing.expectEqual(@as(u64, 3), occupied.ready.neighbor.?.id);
    try std.testing.expect(exchange(&stack.strip, occupied.ready));
    try std.testing.expectEqual(stack.strip.locate(source.key).?.column, stack.strip.locate(members[1].key).?.column);
    var constrained: scroll.Strip = .{};
    defer constrained.deinit(a);
    var tall_members = members;
    tall_members[0].min_height = 500;
    try constrained.sync(a, &tall_members, .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 10, .{});
    var constrained_stack = (try targets.arriveJoin(a, &constrained, tall_members[2], .{ .join = .{ .anchor = tall_members[1].key, .side = .after } }, 0.5)).?;
    defer constrained_stack.strip.deinit(a);
    try std.testing.expect(resolve(a, &constrained_stack.strip, tall_members[0], .bottom_right, true, true, null, .never, 0.5) == .unavailable);
    // An explicit floating quarter stays a screen quarter, not a strip join.
    const floating: scroll.Member = .{ .key = .{ .id = 4 }, .order = 4 };
    try std.testing.expect(resolve(a, &strip, floating, .top_left, false, true, true, .never, 0.5) == .manual);
    try std.testing.expect(resolve(a, &strip, floating, .left, false, false, null, .never, 0.5) == .manual);
    var empty: scroll.Strip = .{};
    defer empty.deinit(a);
    try empty.sync(a, &.{}, .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 10, .{});
    const first = resolve(a, &empty, floating, .left, false, true, null, .never, 0.5);
    try std.testing.expect(first == .ready and first.ready.action == .snap);
    try std.testing.expect(resolve(a, &empty, floating, .right, false, true, null, .never, 0.5) == .unavailable);
    try std.testing.expect(resolve(a, &empty, floating, .top_left, false, true, null, .never, 0.5) == .unavailable);
}
