//! The gutter between adjacent scrolling tiles is a shared resize handle.
//! Its geometry is derived from the same placed rectangles as the windows.
const std = @import("std");
const scroll = @import("scroll_layout.zig");
const Strip = scroll.Strip;
const Key = scroll.Key;
const Axes = scroll.Axes;

pub const Seam = struct {
    first: Key,
    second: Key,
    along: bool,
    first_size: i32,
    second_size: i32,
};

/// The actual gap between two facing, overlapping rectangles.
fn gutterBetween(axes: Axes, near: scroll.Box, far: scroll.Box, along: bool, gap: i32) ?scroll.Box {
    const end = if (along) axes.main(near) + axes.mainLen(near) else axes.cross(near) + axes.crossLen(near);
    const start = if (along) axes.main(far) else axes.cross(far);
    if (start - end != gap) return null;
    const low = if (along) @max(axes.cross(near), axes.cross(far)) else @max(axes.main(near), axes.main(far));
    const high = if (along)
        @min(axes.cross(near) + axes.crossLen(near), axes.cross(far) + axes.crossLen(far))
    else
        @min(axes.main(near) + axes.mainLen(near), axes.main(far) + axes.mainLen(far));
    if (high <= low) return null;
    return if (along) axes.make(end, low, gap, high - low) else axes.make(low, end, high - low, gap);
}

/// The line is owned only by the leading tile, so no shared edge is painted
/// twice. A wide configured gap keeps its space around the centered line.
pub fn trailingLine(strip: *const Strip, owner: Key, along: bool) ?scroll.Box {
    if (!strip.border_seams or strip.inner_gap == 0) return null;
    const from = strip.locate(owner) orelse return null;
    const source = strip.getMember(owner) orelse return null;
    if (!source.active or source.cover != .none) return null;
    const box = strip.rectangle(owner) orelse return null;
    const axes = Axes.of(strip.direction);
    var result: ?scroll.Box = null;
    for (strip.columns.items, 0..) |column, i| {
        if ((i != from.column) != along or column.cover != .none) continue;
        for (column.cells.items) |cell| {
            if (!cell.member.active or cell.member.cover != .none or std.meta.eql(owner, cell.member.key)) continue;
            const far = cell.rect orelse continue;
            const gap = gutterBetween(axes, box, far, along, strip.inner_gap) orelse continue;
            // Fixed-width clients can leave empty space inside a column.
            if (along and (axes.mainLen(box) != strip.columns.items[from.column].size or axes.mainLen(far) != column.size)) continue;
            if (result) |old| {
                const low = if (along) @min(axes.cross(old), axes.cross(gap)) else @min(axes.main(old), axes.main(gap));
                const high = if (along)
                    @max(axes.cross(old) + axes.crossLen(old), axes.cross(gap) + axes.crossLen(gap))
                else
                    @max(axes.main(old) + axes.mainLen(old), axes.main(gap) + axes.mainLen(gap));
                result = if (along) axes.make(axes.main(gap), low, axes.mainLen(gap), high - low) else axes.make(low, axes.cross(gap), high - low, axes.crossLen(gap));
            } else result = gap;
        }
    }
    const gap = result orelse return null;
    const width = @min(scroll.border_seam_width, strip.inner_gap);
    const offset = @divTrunc(strip.inner_gap - width, 2);
    return if (along)
        axes.make(axes.main(gap) + offset, axes.cross(gap), width, axes.crossLen(gap))
    else
        axes.make(axes.main(gap), axes.cross(gap) + offset, axes.mainLen(gap), width);
}

/// Back only the rounded corners that meet a tight seam. Probe the gutter
/// beside each corner using the same adjacency rules as the resize handle.
pub fn cornerBacking(strip: *const Strip, owner: Key, frame: scroll.Box, depth: i32) [4]?scroll.Box {
    var boxes: [4]?scroll.Box = @splat(null);
    if (!strip.border_seams or strip.inner_gap > scroll.border_seam_width or depth <= 0) return boxes;
    const size = @min(depth, @min(frame.width, frame.height));
    if (size <= 0) return boxes;
    const right = frame.x + frame.width;
    const bottom = frame.y + frame.height;
    for ([_]bool{ false, true, false, true }, [_]bool{ false, false, true, true }, &boxes) |is_right, is_bottom, *box| {
        const inside_x = if (is_right) right - 1 else frame.x;
        const inside_y = if (is_bottom) bottom - 1 else frame.y;
        const outside_x = if (is_right) right else frame.x - 1;
        const outside_y = if (is_bottom) bottom else frame.y - 1;
        if (pick(strip, owner, outside_x, inside_y) == null and
            pick(strip, owner, inside_x, outside_y) == null) continue;
        box.* = .{
            .x = if (is_right) frame.width - size else 0,
            .y = if (is_bottom) frame.height - size else 0,
            .width = size,
            .height = size,
        };
    }
    return boxes;
}

pub fn pick(strip: *const Strip, owner: Key, x: i32, y: i32) ?Seam {
    if (!strip.border_seams or strip.inner_gap == 0) return null;
    const from = strip.locate(owner) orelse return null;
    const source = strip.getMember(owner) orelse return null;
    if (!source.active or source.cover != .none) return null;
    const a = strip.rectangle(owner) orelse return null;
    const axes = Axes.of(strip.direction);
    const main = if (axes.horizontal) x else y;
    const cross = if (axes.horizontal) y else x;
    const outside_main = main < axes.main(a) or main >= axes.main(a) + axes.mainLen(a);
    const outside_cross = cross < axes.cross(a) or cross >= axes.cross(a) + axes.crossLen(a);
    // Corners and exposed edges still use the ordinary resize logic.
    if (outside_main == outside_cross) return null;

    for (strip.columns.items, 0..) |column, index| {
        if ((index != from.column) != outside_main or column.cover != .none) continue;
        for (column.cells.items) |cell| {
            if (!cell.member.active or cell.member.cover != .none or std.meta.eql(owner, cell.member.key)) continue;
            const b = cell.rect orelse continue;
            const peer_main = axes.main(b);
            const peer_cross = axes.cross(b);
            const first_a = if (outside_main) axes.main(a) < peer_main else axes.cross(a) < peer_cross;
            const near = if (first_a) a else b;
            const far = if (first_a) b else a;
            const gutter = gutterBetween(axes, near, far, outside_main, strip.inner_gap) orelse continue;
            if (x < gutter.x or x >= gutter.x + gutter.width or y < gutter.y or y >= gutter.y + gutter.height) continue;
            if (outside_main) {
                if (axes.mainLen(a) != strip.columns.items[from.column].size or axes.mainLen(b) != column.size) continue;
            } else {
                // A max-constrained client can occupy less than its cell. Do
                // not infer the old weights from those centered frames.
                var used: i32 = 0;
                for (column.cells.items) |sibling| {
                    if (sibling.rect) |rect| used += axes.crossLen(rect);
                }
                if (used + strip.inner_gap * @as(i32, @intCast(column.stackCount() - 1)) != strip.crossExtent()) continue;
            }
            return .{
                .first = if (first_a) owner else cell.member.key,
                .second = if (first_a) cell.member.key else owner,
                .along = outside_main,
                .first_size = if (outside_main) axes.mainLen(near) else axes.crossLen(near),
                .second_size = if (outside_main) axes.mainLen(far) else axes.crossLen(far),
            };
        }
    }
    return null;
}

/// Find the nearest shared seam while the pointer is still inside either
/// neighbor. This drives paint only; the resize hit area remains the gutter.
pub fn pickNear(strip: *const Strip, owner: Key, x: i32, y: i32, reach: u32) ?Seam {
    if (!strip.border_seams) return null;
    const box = strip.rectangle(owner) orelse return null;
    const Anchor = struct { x: i32, y: i32, distance: u32 };
    const right = box.x + box.width;
    const bottom = box.y + box.height;
    const candidates = [_]Anchor{
        .{ .x = box.x - 1, .y = y, .distance = @abs(x - (box.x - 1)) },
        .{ .x = right, .y = y, .distance = @abs(x - right) },
        .{ .x = x, .y = box.y - 1, .distance = @abs(y - (box.y - 1)) },
        .{ .x = x, .y = bottom, .distance = @abs(y - bottom) },
    };
    var nearest: ?Seam = null;
    var best = reach;
    for (candidates) |candidate| {
        if (candidate.distance >= best) continue;
        if (pick(strip, owner, candidate.x, candidate.y)) |pair| {
            nearest = pair;
            best = candidate.distance;
        }
    }
    return nearest;
}

const Limits = struct { min: i32, max: i32 };

fn mainLimits(strip: *const Strip, index: usize, original_size: i32) Limits {
    const axes = Axes.of(strip.direction);
    var limit: Limits = .{ .min = strip.widthPixels(scroll.min_fraction), .max = strip.widthPixels(1) };
    for (strip.columns.items[index].cells.items) |cell| {
        if (!cell.member.active) continue;
        limit.min = @max(limit.min, axes.minMain(cell.member));
        const max = axes.maxMain(cell.member);
        if (max > 0 and cell.rect != null) limit.max = @min(limit.max, max);
    }
    // An already larger slot may contain a narrower centered client.
    limit.min = @min(limit.min, original_size);
    limit.max = @max(limit.max, original_size);
    return limit;
}

fn crossLimits(strip: *const Strip, key: Key) ?Limits {
    const axes = Axes.of(strip.direction);
    const member = strip.getMember(key) orelse return null;
    if (!member.active or member.cover != .none) return null;
    const max = axes.maxCross(member);
    return .{ .min = axes.minCross(member), .max = if (max > 0) max else strip.crossExtent() };
}

pub fn resize(strip: *Strip, snapshot: *const Strip, seam: Seam, delta: i32) bool {
    if (snapshot.direction != strip.direction) return false;
    const first = strip.locate(seam.first) orelse return false;
    const second = strip.locate(seam.second) orelse return false;
    if ((first.column != second.column) != seam.along) return false;
    if (strip.columns.items[first.column].cover != .none or strip.columns.items[second.column].cover != .none) return false;
    if (strip.rectangle(seam.first) == null or strip.rectangle(seam.second) == null) return false;
    const a = if (seam.along) mainLimits(strip, first.column, seam.first_size) else crossLimits(strip, seam.first) orelse return false;
    const b = if (seam.along) mainLimits(strip, second.column, seam.second_size) else crossLimits(strip, seam.second) orelse return false;
    const total = seam.first_size + seam.second_size;
    const lo = @max(a.min, total - b.max);
    const hi = @min(a.max, total - b.min);
    if (lo > hi) return false;
    const size = std.math.clamp(seam.first_size +| delta, lo, hi);
    if (seam.along) {
        strip.setWidthPixels(seam.first, size);
        strip.setWidthPixels(seam.second, total - size);
        return true;
    }

    // Keep other cells fixed. Use their original pixel sizes as weights so
    // the cumulative rounding in place() leaves their boundaries unchanged.
    const original = snapshot.locate(seam.first) orelse return false;
    const axes = Axes.of(strip.direction);
    const column = &strip.columns.items[first.column];
    var scaled: f64 = 0;
    const available = strip.crossExtent() - strip.inner_gap * @as(i32, @intCast(column.stackCount() - 1));
    if (available <= 0) return false;
    const original_column = &snapshot.columns.items[original.column];
    for (column.cells.items) |cell| {
        if (!cell.member.active) continue;
        const at = snapshot.locate(cell.member.key) orelse return false;
        if (at.column != original.column) return false;
        const rect = original_column.cells.items[at.cell].rect orelse return false;
        scaled += @floatFromInt(axes.crossLen(rect));
    }
    if (scaled != @as(f64, @floatFromInt(available))) return false;
    for (column.cells.items) |*cell| {
        if (!cell.member.active) continue;
        const at = snapshot.locate(cell.member.key).?;
        const rect = original_column.cells.items[at.cell].rect.?;
        const pixels = if (std.meta.eql(cell.member.key, seam.first)) size else if (std.meta.eql(cell.member.key, seam.second)) total - size else axes.crossLen(rect);
        cell.weight = 20 * @as(f64, @floatFromInt(pixels)) / scaled;
    }
    return true;
}

test "zero-gap Border columns trade width without widening the outside edges" {
    const a: Key = .{ .id = 1 };
    const b: Key = .{ .id = 2 };
    var strip: Strip = .{};
    defer strip.deinit(std.testing.allocator);
    const members = [_]scroll.Member{ .{ .key = a, .min_width = 240 }, .{ .key = b, .min_width = 220 } };
    const viewport: scroll.Box = .{ .x = 0, .y = 0, .width = 1000, .height = 700 };
    try strip.sync(std.testing.allocator, &members, viewport, 0, .{});
    try std.testing.expectEqual(@as(i32, 0), strip.inner_gap);
    try std.testing.expect(pick(&strip, a, 500, 350) == null);
    try strip.sync(std.testing.allocator, &members, viewport, 0, .{ .border_seams = true });
    try std.testing.expectEqual(@as(i32, 0), strip.gap);
    try std.testing.expectEqual(scroll.border_seam_width, strip.inner_gap);
    const first = strip.rectangle(a).?;
    const second = strip.rectangle(b).?;
    const gap = first.x + first.width;
    try std.testing.expectEqual(scroll.Box{ .x = gap, .y = first.y, .width = scroll.border_seam_width, .height = first.height }, trailingLine(&strip, a, true).?);
    try std.testing.expect(trailingLine(&strip, b, true) == null);
    try std.testing.expect(pick(&strip, a, gap - 1, 350) == null);
    try std.testing.expect(pick(&strip, b, second.x, 350) == null);
    const pair = pick(&strip, a, gap, 350) orelse return error.MissingSeam;
    for (0..@as(usize, @intCast(scroll.border_seam_width))) |pixel| {
        try std.testing.expectEqual(pair, pick(&strip, b, gap + @as(i32, @intCast(pixel)), 350).?);
    }
    try std.testing.expectEqual(pair, pickNear(&strip, a, gap - 14, 350, 56).?);
    try std.testing.expectEqual(pair, pickNear(&strip, b, gap + 14, 350, 56).?);
    try std.testing.expect(pickNear(&strip, a, gap - 56, 350, 56) == null);
    var before = try strip.clone(std.testing.allocator);
    defer before.deinit(std.testing.allocator);
    try std.testing.expect(resize(&strip, &before, pair, 90));
    try strip.rearrange(std.testing.allocator);
    try std.testing.expectEqual(first.x, strip.rectangle(a).?.x);
    try std.testing.expectEqual(first.width + 90, strip.rectangle(a).?.width);
    try std.testing.expectEqual(second.x + second.width, strip.rectangle(b).?.x + strip.rectangle(b).?.width);
    try std.testing.expect(resize(&strip, &before, pair, 1000));
    try strip.rearrange(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 220), strip.rectangle(b).?.width);
}

test "a stack seam trades space only between its two adjacent members" {
    const a: Key = .{ .id = 1 };
    const b: Key = .{ .id = 2 };
    const c: Key = .{ .id = 3 };
    var strip: Strip = .{};
    defer strip.deinit(std.testing.allocator);
    const members = [_]scroll.Member{ .{ .key = a }, .{ .key = b }, .{ .key = c } };
    try strip.sync(std.testing.allocator, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 700 }, 1, .{ .border_seams = true });
    try std.testing.expect(try strip.consume(std.testing.allocator, b, .before));
    try std.testing.expect(try strip.consume(std.testing.allocator, c, .before));
    try strip.rearrange(std.testing.allocator);
    const first = strip.rectangle(a).?;
    const middle = strip.rectangle(b).?;
    const last = strip.rectangle(c).?;
    const backed = cornerBacking(&strip, b, middle, 10);
    for (backed) |corner| try std.testing.expect(corner != null);
    const pair = pick(&strip, a, first.x + @divTrunc(first.width, 2), first.y + first.height) orelse return error.MissingSeam;
    try std.testing.expect(!pair.along);
    var before = try strip.clone(std.testing.allocator);
    defer before.deinit(std.testing.allocator);
    try std.testing.expect(resize(&strip, &before, pair, 45));
    try strip.rearrange(std.testing.allocator);
    try std.testing.expectEqual(first.height + 45, strip.rectangle(a).?.height);
    try std.testing.expectEqual(middle.height - 45, strip.rectangle(b).?.height);
    try std.testing.expectEqual(last, strip.rectangle(c).?);
}

test "tight seams back both ends on both tiles, without filling open corners" {
    const allocator = std.testing.allocator;
    const first: Key = .{ .id = 1 };
    const second: Key = .{ .id = 2 };
    const members = [_]scroll.Member{ .{ .key = first }, .{ .key = second } };
    const viewport: scroll.Box = .{ .x = 80, .y = 24, .width = 1000, .height = 700 };
    for ([_]scroll.Direction{ .horizontal, .vertical }) |direction| {
        var strip: Strip = .{};
        defer strip.deinit(allocator);
        const opts: scroll.Options = .{ .direction = direction, .border_seams = true };
        try strip.sync(allocator, &members, viewport, 0, opts);
        const a = strip.rectangle(first).?;
        const b = strip.rectangle(second).?;
        const first_boxes = cornerBacking(&strip, first, a, 12);
        const second_boxes = cornerBacking(&strip, second, b, 12);
        const expected_first: [4]bool = if (direction == .horizontal) .{ false, true, false, true } else .{ false, false, true, true };
        const expected_second: [4]bool = if (direction == .horizontal) .{ true, false, true, false } else .{ true, true, false, false };
        for (first_boxes, expected_first) |box, expected| try std.testing.expectEqual(expected, box != null);
        for (second_boxes, expected_second) |box, expected| try std.testing.expectEqual(expected, box != null);
        try std.testing.expectEqual(scroll.Box{ .x = a.width - 12, .y = a.height - 12, .width = 12, .height = 12 }, first_boxes[3].?);
        try std.testing.expectEqual(scroll.Box{ .x = 0, .y = 0, .width = 12, .height = 12 }, second_boxes[0].?);
        try std.testing.expectEqual([4]?scroll.Box{ null, null, null, null }, cornerBacking(&strip, first, a, 0));

        try strip.sync(allocator, &members, viewport, 8, opts);
        try std.testing.expectEqual([4]?scroll.Box{ null, null, null, null }, cornerBacking(&strip, first, strip.rectangle(first).?, 12));
    }
}
