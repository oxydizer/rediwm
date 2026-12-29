//! Measuring columns and placing cells in layout coordinates.

const std = @import("std");
const Allocator = std.mem.Allocator;
const auto = @import("auto_layout.zig");
const Box = auto.Box;
const scroll_layout_mod = @import("scroll_layout.zig");
const Strip = scroll_layout_mod.Strip;
const Direction = scroll_layout_mod.Direction;
const Column = scroll_layout_mod.Column;
const Axes = scroll_layout_mod.Axes;

fn coverBox(strip: *const Strip, cover: auto.Cover) Box {
    return if (cover == .fullscreen) strip.fullscreen_box orelse strip.viewport else strip.viewport;
}

/// Puts `members` in the cells they have now, in the order given. Column
/// widths and stack weights stay with their places. False if nothing moved.
pub fn reorderMembers(strip: *Strip, allocator: Allocator, members: []const auto.Member) bool {
    if (members.len < 2) return false;
    var next: usize = 0;
    var changed = false;
    for (strip.columns.items) |*column| for (column.cells.items) |*cell| {
        const represented = for (members) |member| {
            if (std.meta.eql(cell.member.key, member.key)) break true;
        } else false;
        if (!represented) continue;
        const member = members[next];
        next += 1;
        if (std.meta.eql(cell.member.key, member.key)) continue;
        cell.member = member;
        changed = true;
    };
    if (changed) expelOverflow(strip, allocator, .strip_order) catch |err|
        std.log.warn("strip reorder overflow: {t}", .{err});
    return changed;
}

pub fn expelOverflow(strip: *Strip, allocator: Allocator, order: enum { admission, strip_order }) !void {
    const axes = Axes.of(strip.direction);
    var moved = false;
    var index: usize = 0;
    while (index < strip.columns.items.len) : (index += 1) {
        while (true) {
            const column = &strip.columns.items[index];
            if (column.stackCount() < 2) break;
            var needed: i32 = -strip.inner_gap;
            var newest: ?usize = null;
            for (column.cells.items, 0..) |cell, i| if (cell.member.active and cell.member.cover == .none) {
                needed +|= axes.minCross(cell.member) +| strip.inner_gap;
                if (order == .strip_order or newest == null or cell.member.order > column.cells.items[newest.?].member.order) newest = i;
            };
            if (needed <= strip.crossExtent()) break;
            const cell = column.cells.items[newest.?];
            var lone: Column = .{ .width = column.width };
            errdefer lone.deinit(allocator);
            if (order == .strip_order) try lone.cells.appendSlice(allocator, column.cells.items[newest.?..]) else try lone.cells.append(allocator, .{ .member = cell.member });
            try strip.columns.insert(allocator, index + 1, lone);
            if (order == .strip_order) strip.columns.items[index].cells.shrinkRetainingCapacity(newest.?) else _ = strip.columns.items[index].cells.orderedRemove(newest.?);
            moved = true;
        }
    }
    if (moved) strip.arrange(strip.viewport, @intCast(strip.gap), strip.direction);
}

/// Measures every column and places every member at the current view.
/// A new main length (another display or resolution, or a transposed
/// strip) scales the view with the columns, whose widths are fractions
/// of it, so the same stretch of the strip stays in view.
pub fn arrange(strip: *Strip, viewport: Box, requested_gap: u32, direction: Direction) void {
    const axes = Axes.of(direction);
    const old_span = strip.column_span;
    strip.viewport = viewport;
    strip.direction = direction;
    const max_gap = @max(0, @divTrunc(@min(viewport.width, viewport.height) - 1, 2));
    strip.gap = @intCast(@min(requested_gap, @as(u32, @intCast(max_gap))));
    strip.inner_gap = if (strip.border_seams) @min(max_gap, @max(scroll_layout_mod.border_seam_width, strip.gap)) else strip.gap;
    strip.content = @max(0, axes.mainLen(viewport) - 2 * strip.gap);
    const span = @as(f64, @floatFromInt(strip.content + strip.inner_gap)) * strip.width_scale;
    strip.column_span = span;
    if (old_span > 0 and span > 0 and span != old_span) {
        const scaled = strip.view * span / old_span;
        // Unrounded, so going back restores the view; snap the float noise.
        strip.view = if (@abs(scaled - @round(scaled)) < 1e-6) @round(scaled) else scaled;
    }
    var pos: i32 = 0;
    var any = false;
    var trailing: i32 = 0;
    var rounding: f64 = 0;
    for (strip.columns.items) |*column| {
        column.start = pos;
        column.size = 0;
        column.tile_size = 0;
        column.cover = .none;
        var widest: i32 = 0;
        for (column.cells.items) |cell| if (cell.member.active) {
            switch (cell.member.cover) {
                .none => widest = @max(widest, axes.minMain(cell.member)),
                .fullscreen => column.cover = .fullscreen,
                .maximized => if (column.cover == .none) {
                    column.cover = .maximized;
                },
            }
        };
        if (widest == 0 and column.cover == .none) continue;
        if (widest > 0) {
            // Carry the rounding remainder so fractions that fill the viewport
            // also fit in pixels, even with an odd-width gutter.
            const exact_span = column.width * span + rounding;
            const rounded_span = @round(exact_span);
            const tile_size = @as(i32, @intFromFloat(rounded_span)) - strip.inner_gap;
            column.tile_size = @max(tile_size, widest);
            rounding = if (tile_size >= widest) exact_span - rounded_span else 0;
        }
        if (column.cover != .none) rounding = 0;
        column.size = column.tile_size;
        var leading: i32 = 0;
        var extra_trailing: i32 = 0;
        if (column.cover != .none) {
            column.size = @max(strip.content, column.tile_size);
            const area = coverBox(strip, column.cover);
            // The cover paints through the outer gaps and, in fullscreen,
            // across the reserved panels. Keep that space between columns.
            leading = @max(0, axes.main(viewport) + strip.gap - axes.main(area));
            extra_trailing = @max(0, axes.main(area) + axes.mainLen(area) - axes.main(viewport) - strip.gap - column.size);
        }
        if (any) pos += strip.inner_gap + trailing + leading;
        any = true;
        trailing = extra_trailing;
        column.start = pos;
        pos += column.size;
    }
    strip.extent = pos;
    strip.place();
}

/// Positions members from the measured columns and the current view.
pub fn place(strip: *Strip) void {
    const axes = Axes.of(strip.direction);
    const origin_main = axes.main(strip.viewport) + strip.gap - @as(i32, @intFromFloat(@round(strip.view)));
    const origin_cross = axes.cross(strip.viewport) + strip.gap;
    const across = strip.crossExtent();
    for (strip.columns.items) |*column| {
        const active = column.stackCount();
        var weights: f64 = 0;
        var remaining_min: i64 = 0;
        for (column.cells.items) |*cell| {
            cell.rect = null;
            if (!cell.member.active) continue;
            if (cell.member.cover == .none) {
                weights += cell.weight;
                remaining_min += axes.minCross(cell.member);
            } else {
                const area = coverBox(strip, cell.member.cover);
                const offset = column.start + origin_main - axes.main(strip.viewport) - strip.gap;
                cell.rect = axes.make(axes.main(area) + offset, axes.cross(area), axes.mainLen(area), axes.crossLen(area));
            }
        }
        if (active == 0) continue;
        const gaps: i32 = strip.inner_gap * @as(i32, @intCast(active - 1));
        const available = @max(0, across - gaps);
        // `used` counts member sizes only; `offset` adds the gaps.
        var used: i32 = 0;
        var offset: i32 = 0;
        var seen: usize = 0;
        var used_weight: f64 = 0;
        for (column.cells.items) |*cell| {
            if (!cell.member.active or cell.member.cover != .none) continue;
            seen += 1;
            used_weight += cell.weight;
            // Cumulative rounding: the last member ends exactly at the edge.
            const end: i32 = if (seen == active) available else @intFromFloat(@round(@as(f64, @floatFromInt(available)) * used_weight / weights));
            const minimum = axes.minCross(cell.member);
            remaining_min -= minimum;
            // Leave enough room for later members' minimum sizes, even
            // when a keyboard resize gives this member most of the weight.
            const budget: i32 = @intCast(@max(0, available - used - remaining_min));
            const size = @max(minimum, @min(end - used, budget));
            used += size;
            var main_len = column.tile_size;
            var main_at = origin_main + column.start;
            const max_main = axes.maxMain(cell.member);
            if (max_main > 0 and max_main < main_len) {
                main_len = @max(axes.minMain(cell.member), max_main);
                main_at += @divTrunc(column.tile_size - main_len, 2);
            }
            var cross_len = size;
            var cross_at = origin_cross + offset;
            const max_cross = axes.maxCross(cell.member);
            if (max_cross > 0 and max_cross < cross_len) {
                cross_len = @max(axes.minCross(cell.member), max_cross);
                cross_at += @divTrunc(size - cross_len, 2);
            }
            cell.rect = axes.make(main_at, cross_at, main_len, cross_len);
            offset += size + strip.inner_gap;
        }
    }
}

test "a new member order keeps columns, widths and members it does not name" {
    const a = std.testing.allocator;
    var strip: Strip = .{};
    defer strip.deinit(a);
    var members: [4]auto.Member = undefined;
    for (&members, 1..) |*member, id| member.* = .{ .key = .{ .id = id }, .order = id };
    try strip.sync(a, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 600 }, 10, .{});
    strip.columns.items[0].width = 0.4;
    // Columns are 1 over 4, then 2, then 3, which has no chip.
    strip.remove(a, members[3].key);
    try std.testing.expect(try strip.insertDrop(a, members[3], .{ .join = .{ .anchor = members[0].key, .side = .after } }, 0.5));
    try std.testing.expect(reorderMembers(&strip, a, &.{ members[3], members[1], members[0] }));
    try std.testing.expectEqual(@as(usize, 3), strip.columns.items.len);
    try std.testing.expectEqual(@as(f64, 0.4), strip.columns.items[0].width);
    for ([_]struct { u64, usize, usize }{ .{ 4, 0, 0 }, .{ 2, 0, 1 }, .{ 1, 1, 0 }, .{ 3, 2, 0 } }) |want| {
        const at = strip.locate(.{ .id = want[0] }).?;
        try std.testing.expectEqual(want[1], at.column);
        try std.testing.expectEqual(want[2], at.cell);
    }
    try std.testing.expect(!reorderMembers(&strip, a, &.{ members[3], members[1], members[0] }));
}
