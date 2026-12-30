//! The gutter between adjacent scrolling tiles is a shared resize handle.
//! Its geometry is derived from the same placed rectangles as the windows.
const std = @import("std");
const scroll = @import("scroll_layout.zig");
const window_shape = @import("ui").window_shape;
const Edge = @import("desktop_model").paired_presentation.Edge;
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

pub const Side = enum { left, top, right, bottom };

/// Along one side of a frame, from its top or left end.
pub const Span = struct { from: f64, to: f64 };

/// The part of a side that is straight and lies on the frame's edge. An outline
/// can leave several on one side: the longest counts. Null if there is none.
pub fn straightEdge(width: i32, height: i32, radius: f32, outline: ?window_shape.Resolved, side: Side) ?Span {
    const lengths = [2]f64{ @floatFromInt(width), @floatFromInt(height) };
    const run: usize = if (side == .left or side == .right) 1 else 0;
    const shape = outline orelse {
        const span: Span = .{ .from = @max(0, radius), .to = lengths[run] - @max(0, radius) };
        return if (span.to > span.from) span else null;
    };
    const across = 1 - run;
    const edge = if (side == .right or side == .bottom) lengths[across] else 0;
    var longest: ?Span = null;
    for (shape.points[0..shape.count], 0..) |start, i| {
        const end = shape.points[(i + 1) % shape.count];
        if (@abs(start[across] - edge) > 0.01 or @abs(end[across] - edge) > 0.01) continue;
        const span: Span = .{ .from = @min(start[run], end[run]), .to = @max(start[run], end[run]) };
        if (longest) |old| if (span.to - span.from <= old.to - old.from) continue;
        longest = span;
    }
    return longest;
}

const Tile = struct { key: Key, box: scroll.Box };

/// The gutter only as far as both facing edges are straight, so nothing is
/// painted or held beside a curve. Whole logical pixels inside that: the line
/// and the handle then end at the same device pixel at any scale. `shapes` has
/// `edge(key, box, side) ?Span` for the frames as they are placed.
fn segmentBetween(axes: Axes, shapes: anytype, near: Tile, far: Tile, along: bool, gap: i32) ?scroll.Box {
    var box = gutterBetween(axes, near.box, far.box, along, gap) orelse return null;
    const upright = along == axes.horizontal;
    const first = shapes.edge(near.key, near.box, @as(Side, if (upright) .right else .bottom)) orelse return null;
    const second = shapes.edge(far.key, far.box, @as(Side, if (upright) .left else .top)) orelse return null;
    const first_at: f64 = @floatFromInt(if (upright) near.box.y else near.box.x);
    const second_at: f64 = @floatFromInt(if (upright) far.box.y else far.box.x);
    const from: i32 = @intFromFloat(@ceil(@max(first_at + first.from, second_at + second.from)));
    const to: i32 = @intFromFloat(@floor(@min(first_at + first.to, second_at + second.to)));
    if (to <= from) return null;
    if (upright) {
        box.y = from;
        box.height = to - from;
    } else {
        box.x = from;
        box.width = to - from;
    }
    return box;
}

const At = struct { column: usize, cell: usize };
const Pair = struct { seam: Seam, box: scroll.Box };

/// The seam between two tiles, `near` before `far`: the one rule for what is
/// painted, held and lit. None unless they can really trade space now.
fn pairBetween(strip: *const Strip, shapes: anytype, near_at: At, far_at: At) ?Pair {
    const along = near_at.column != far_at.column;
    const columns = strip.columns.items;
    if (columns[near_at.column].cover != .none or columns[far_at.column].cover != .none) return null;
    const near = &columns[near_at.column].cells.items[near_at.cell];
    const far = &columns[far_at.column].cells.items[far_at.cell];
    for ([_]scroll.Member{ near.member, far.member }) |member| if (!member.active or member.cover != .none) return null;
    const first: Tile = .{ .key = near.member.key, .box = near.rect orelse return null };
    const second: Tile = .{ .key = far.member.key, .box = far.rect orelse return null };
    const axes = Axes.of(strip.direction);
    const box = segmentBetween(axes, shapes, first, second, along, strip.inner_gap) orelse return null;
    if (along) {
        // Fixed-width clients can leave empty space inside a column.
        if (axes.mainLen(first.box) != columns[near_at.column].size or axes.mainLen(second.box) != columns[far_at.column].size) return null;
    } else {
        // A max-constrained client can occupy less than its cell. Do
        // not infer the old weights from those centered frames.
        const column = &columns[near_at.column];
        var used: i32 = 0;
        for (column.cells.items) |cell| {
            if (cell.rect) |rect| used += axes.crossLen(rect);
        }
        if (used + strip.inner_gap * @as(i32, @intCast(column.stackCount() - 1)) != strip.crossExtent()) return null;
    }
    const seam: Seam = .{
        .first = first.key,
        .second = second.key,
        .along = along,
        .first_size = if (along) axes.mainLen(first.box) else axes.crossLen(first.box),
        .second_size = if (along) axes.mainLen(second.box) else axes.crossLen(second.box),
    };
    const range = tradeRange(strip, seam) orelse return null;
    return if (range.max > range.min) .{ .seam = seam, .box = box } else null;
}

/// The lines after one tile: one for each neighbor it faces, never across the
/// curves between two of them. The leading tile owns them, so no shared edge is
/// painted twice. A wide configured gap keeps its space around the centered line.
pub fn TrailingLines(comptime Shapes: type) type {
    return struct {
        const Self = @This();
        strip: *const Strip,
        shapes: Shapes,
        owner: Key,
        along: bool,
        column: usize = 0,
        cell: usize = 0,

        pub fn next(self: *Self) ?scroll.Box {
            const strip = self.strip;
            if (!strip.border_seams or strip.inner_gap == 0) return null;
            const from = strip.locate(self.owner) orelse return null;
            const axes = Axes.of(strip.direction);
            while (self.column < strip.columns.items.len) : ({
                self.column += 1;
                self.cell = 0;
            }) {
                if ((self.column != from.column) != self.along) continue;
                while (self.cell < strip.columns.items[self.column].cells.items.len) {
                    const at: At = .{ .column = self.column, .cell = self.cell };
                    self.cell += 1;
                    if (at.column == from.column and at.cell == from.cell) continue;
                    var line = (pairBetween(strip, self.shapes, .{ .column = from.column, .cell = from.cell }, at) orelse continue).box;
                    const width = @min(scroll.border_seam_width, strip.inner_gap);
                    const offset = @divTrunc(strip.inner_gap - width, 2);
                    if (self.along == axes.horizontal) {
                        line.x += offset;
                        line.width = width;
                    } else {
                        line.y += offset;
                        line.height = width;
                    }
                    return line;
                }
            }
            return null;
        }
    };
}

pub fn trailingLines(strip: *const Strip, shapes: anytype, owner: Key, along: bool) TrailingLines(@TypeOf(shapes)) {
    return .{ .strip = strip, .shapes = shapes, .owner = owner, .along = along };
}

/// The seam at a point of the gutter. Beside a curved end there is none, and
/// the ordinary edges and corners take the pointer.
pub fn pick(strip: *const Strip, shapes: anytype, owner: Key, x: i32, y: i32) ?Seam {
    if (!strip.border_seams) return null;
    const from = strip.locate(owner) orelse return null;
    const own: At = .{ .column = from.column, .cell = from.cell };
    const a = strip.rectangle(owner) orelse return null;
    const axes = Axes.of(strip.direction);
    const main = if (axes.horizontal) x else y;
    const cross = if (axes.horizontal) y else x;
    const outside_main = main < axes.main(a) or main >= axes.main(a) + axes.mainLen(a);
    const outside_cross = cross < axes.cross(a) or cross >= axes.cross(a) + axes.crossLen(a);
    // Corners and exposed edges still use the ordinary resize logic.
    if (outside_main == outside_cross) return null;

    for (strip.columns.items, 0..) |*column, index| {
        if ((index != own.column) != outside_main) continue;
        for (column.cells.items, 0..) |cell, at| {
            const b = cell.rect orelse continue;
            if (std.meta.eql(owner, cell.member.key)) continue;
            const peer: At = .{ .column = index, .cell = at };
            const leads = if (outside_main) axes.main(a) < axes.main(b) else axes.cross(a) < axes.cross(b);
            const pair = (if (leads) pairBetween(strip, shapes, own, peer) else pairBetween(strip, shapes, peer, own)) orelse continue;
            if (x < pair.box.x or x >= pair.box.x + pair.box.width or y < pair.box.y or y >= pair.box.y + pair.box.height) continue;
            return pair.seam;
        }
    }
    return null;
}

/// Find the nearest shared seam while the pointer is still inside either
/// neighbor. This drives paint only; the resize hit area remains the gutter.
pub fn pickNear(strip: *const Strip, shapes: anytype, owner: Key, x: i32, y: i32, reach: u32) ?Seam {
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
        if (pick(strip, shapes, owner, candidate.x, candidate.y)) |pair| {
            nearest = pair;
            best = candidate.distance;
        }
    }
    return nearest;
}

/// The side of a tile that a drag of the seam moves. One between columns
/// resizes every cell along both; one inside a column only the two beside it.
pub fn movingEdge(strip: *const Strip, seam: Seam, key: Key) ?Edge {
    const first = if (seam.along) blk: {
        const here = strip.locate(key) orelse return null;
        const before = strip.locate(seam.first) orelse return null;
        const after = strip.locate(seam.second) orelse return null;
        if (here.column != before.column and here.column != after.column) return null;
        break :blk here.column == before.column;
    } else if (std.meta.eql(key, seam.first)) true else if (std.meta.eql(key, seam.second)) false else return null;
    return if (seam.along == (strip.direction == .horizontal))
        (if (first) .right else .left)
    else
        (if (first) .bottom else .top);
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

/// The sizes the first tile can take while the second gives or gets the rest.
fn tradeRange(strip: *const Strip, seam: Seam) ?Limits {
    const first = strip.locate(seam.first) orelse return null;
    const second = strip.locate(seam.second) orelse return null;
    const a = if (seam.along) mainLimits(strip, first.column, seam.first_size) else crossLimits(strip, seam.first) orelse return null;
    const b = if (seam.along) mainLimits(strip, second.column, seam.second_size) else crossLimits(strip, seam.second) orelse return null;
    const total = seam.first_size + seam.second_size;
    const range: Limits = .{ .min = @max(a.min, total - b.max), .max = @min(a.max, total - b.min) };
    return if (range.min <= range.max) range else null;
}

pub fn resize(strip: *Strip, snapshot: *const Strip, seam: Seam, delta: i32) bool {
    if (snapshot.direction != strip.direction) return false;
    const first = strip.locate(seam.first) orelse return false;
    const second = strip.locate(seam.second) orelse return false;
    if ((first.column != second.column) != seam.along) return false;
    if (strip.columns.items[first.column].cover != .none or strip.columns.items[second.column].cover != .none) return false;
    if (strip.rectangle(seam.first) == null or strip.rectangle(seam.second) == null) return false;
    const range = tradeRange(strip, seam) orelse return false;
    const total = seam.first_size + seam.second_size;
    const size = std.math.clamp(seam.first_size +| delta, range.min, range.max);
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

/// All tiles alike, for tests.
const Alike = struct {
    radius: f32 = 0,
    outline: ?window_shape.Outline = null,

    pub fn edge(self: Alike, _: Key, box: scroll.Box, side: Side) ?Span {
        const polygon = if (self.outline) |outline| window_shape.resolveFitting(outline, @floatFromInt(box.width), @floatFromInt(box.height), 1) else null;
        return straightEdge(box.width, box.height, self.radius, polygon, side);
    }
};
const square: Alike = .{};

fn onlyLine(strip: *const Strip, shapes: Alike, owner: Key, along: bool) ?scroll.Box {
    var lines = trailingLines(strip, shapes, owner, along);
    const line = lines.next();
    std.debug.assert(lines.next() == null);
    return line;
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
    try std.testing.expect(pick(&strip, square, a, 500, 350) == null);
    try strip.sync(std.testing.allocator, &members, viewport, 0, .{ .border_seams = true });
    try std.testing.expectEqual(@as(i32, 0), strip.gap);
    try std.testing.expectEqual(scroll.border_seam_width, strip.inner_gap);
    const first = strip.rectangle(a).?;
    const second = strip.rectangle(b).?;
    const gap = first.x + first.width;
    try std.testing.expectEqual(scroll.Box{ .x = gap, .y = first.y, .width = scroll.border_seam_width, .height = first.height }, onlyLine(&strip, square, a, true).?);
    try std.testing.expect(onlyLine(&strip, square, b, true) == null);
    try std.testing.expect(pick(&strip, square, a, gap - 1, 350) == null);
    try std.testing.expect(pick(&strip, square, b, second.x, 350) == null);
    const pair = pick(&strip, square, a, gap, 350) orelse return error.MissingSeam;
    for (0..@as(usize, @intCast(scroll.border_seam_width))) |pixel| {
        try std.testing.expectEqual(pair, pick(&strip, square, b, gap + @as(i32, @intCast(pixel)), 350).?);
    }
    try std.testing.expectEqual(pair, pickNear(&strip, square, a, gap - 14, 350, 56).?);
    try std.testing.expectEqual(pair, pickNear(&strip, square, b, gap + 14, 350, 56).?);
    try std.testing.expect(pickNear(&strip, square, a, gap - 56, 350, 56) == null);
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
    const pair = pick(&strip, square, a, first.x + @divTrunc(first.width, 2), first.y + first.height) orelse return error.MissingSeam;
    try std.testing.expect(!pair.along);
    var before = try strip.clone(std.testing.allocator);
    defer before.deinit(std.testing.allocator);
    try std.testing.expect(resize(&strip, &before, pair, 45));
    try strip.rearrange(std.testing.allocator);
    try std.testing.expectEqual(first.height + 45, strip.rectangle(a).?.height);
    try std.testing.expectEqual(middle.height - 45, strip.rectangle(b).?.height);
    try std.testing.expectEqual(last, strip.rectangle(c).?);
}

test "a seam is painted and held only between straight edges, in both directions" {
    const allocator = std.testing.allocator;
    const first: Key = .{ .id = 1 };
    const second: Key = .{ .id = 2 };
    const members = [_]scroll.Member{ .{ .key = first }, .{ .key = second } };
    const round: Alike = .{ .radius = 12.5 };
    for ([_]scroll.Direction{ .horizontal, .vertical }) |direction| for ([_]u32{ 0, 8 }) |gap| {
        var strip: Strip = .{};
        defer strip.deinit(allocator);
        try strip.sync(allocator, &members, .{ .x = 80, .y = 24, .width = 1000, .height = 700 }, gap, .{ .direction = direction, .border_seams = true });
        const a = strip.rectangle(first).?;
        const line = onlyLine(&strip, round, first, true).?;
        const whole = onlyLine(&strip, square, first, true).?;
        const flat = direction == .vertical;
        // The middle stays where it was; only the ends moved, inwards.
        if (flat) {
            try std.testing.expectEqual(scroll.Box{ .x = a.x + 13, .y = whole.y, .width = a.width - 26, .height = 3 }, line);
        } else try std.testing.expectEqual(scroll.Box{ .x = whole.x, .y = a.y + 13, .width = 3, .height = a.height - 26 }, line);
        const at = struct {
            fn at(s: *const Strip, is_flat: bool, gutter: i32, along: i32) ?Seam {
                return if (is_flat) pick(s, round, .{ .id = 1 }, along, gutter) else pick(s, round, .{ .id = 1 }, gutter, along);
            }
        }.at;
        const start = if (flat) line.x else line.y;
        const end = start + (if (flat) line.width else line.height);
        const gutter = if (flat) a.y + a.height else a.x + a.width;
        // The whole width of the gutter is the handle, for as long as the line is.
        for (0..@as(usize, @intCast(strip.inner_gap))) |across| {
            const position = gutter + @as(i32, @intCast(across));
            try std.testing.expect(at(&strip, flat, position, start) != null and at(&strip, flat, position, end - 1) != null);
            try std.testing.expect(at(&strip, flat, position, start - 1) == null and at(&strip, flat, position, end) == null);
        }
        // The glow follows the same rule.
        const near = if (flat) pickNear(&strip, round, first, start - 1, gutter - 4, 56) else pickNear(&strip, round, first, gutter - 4, start - 1, 56);
        try std.testing.expect(near == null);
        // Two arcs that meet leave nothing, and nothing negative.
        const long = @as(f32, @floatFromInt(if (flat) a.width else a.height)) / 2;
        try std.testing.expect(onlyLine(&strip, .{ .radius = long }, first, true) == null and onlyLine(&strip, .{ .radius = long - 0.4 }, first, true) == null);
        try std.testing.expect(onlyLine(&strip, .{ .radius = 4000 }, first, true) == null);
    };
}

test "a tile beside a stack has one line for each neighbor, with their curves between" {
    const allocator = std.testing.allocator;
    const tall: Key = .{ .id = 1 };
    const upper: Key = .{ .id = 2 };
    const lower: Key = .{ .id = 3 };
    const round: Alike = .{ .radius = 10 };
    const members = [_]scroll.Member{ .{ .key = tall }, .{ .key = upper }, .{ .key = lower } };
    var strip: Strip = .{};
    defer strip.deinit(allocator);
    try strip.sync(allocator, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 701 }, 0, .{ .border_seams = true });
    try std.testing.expect(try strip.consume(allocator, lower, .before));
    try strip.rearrange(allocator);
    const above = strip.rectangle(upper).?;
    const below = strip.rectangle(lower).?;
    const x = strip.rectangle(tall).?.x + strip.rectangle(tall).?.width;
    var lines = trailingLines(&strip, round, tall, true);
    try std.testing.expectEqual(scroll.Box{ .x = x, .y = above.y + 10, .width = 3, .height = above.height - 20 }, lines.next().?);
    try std.testing.expectEqual(scroll.Box{ .x = x, .y = below.y + 10, .width = 3, .height = below.height - 20 }, lines.next().?);
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqual(upper, pick(&strip, round, tall, x, below.y - 14).?.second);
    try std.testing.expect(pick(&strip, round, tall, x, below.y - 4) == null and pick(&strip, round, tall, x, below.y + 9) == null);
    try std.testing.expectEqual(lower, pick(&strip, round, tall, x, below.y + 10).?.second);
    // Inside the stack the line is flat and as wide as both straight edges.
    try std.testing.expectEqual(scroll.Box{ .x = above.x + 10, .y = above.y + above.height, .width = above.width - 20, .height = 3 }, onlyLine(&strip, round, upper, false).?);
}

test "no seam to a tile that covers the display or cannot trade space" {
    const allocator = std.testing.allocator;
    const first: Key = .{ .id = 1 };
    const second: Key = .{ .id = 2 };
    const Case = struct { cover: @FieldType(scroll.Member, "cover") = .none, fixed: bool = false, seam: bool };
    for ([_]Case{ .{ .seam = true }, .{ .cover = .maximized, .seam = false }, .{ .cover = .fullscreen, .seam = false }, .{ .fixed = true, .seam = false }, .{ .seam = true } }) |case| {
        var strip: Strip = .{};
        defer strip.deinit(allocator);
        // Both as small as they can be: neither has a pixel to give.
        const least: i32 = if (case.fixed) 499 else 100;
        const members = [_]scroll.Member{ .{ .key = first, .cover = case.cover }, .{ .key = second, .min_width = least } };
        try strip.sync(allocator, &members, .{ .x = 0, .y = 0, .width = 1000, .height = 700 }, 0, .{ .border_seams = true });
        if (case.fixed) strip.columns.items[0].cells.items[0].member.min_width = strip.rectangle(first).?.width;
        const near = strip.rectangle(first).?;
        const far = strip.rectangle(second).?;
        try std.testing.expectEqual(case.seam, onlyLine(&strip, square, first, true) != null);
        try std.testing.expectEqual(case.seam, pick(&strip, square, first, near.x + near.width, 300) != null);
        try std.testing.expectEqual(case.seam, pick(&strip, square, second, far.x - 1, 300) != null);
        try std.testing.expectEqual(case.seam, pickNear(&strip, square, second, far.x + 5, 300, 56) != null);
    }
}

test "straight edges of outlines: cuts, a side without one, and the longest of several" {
    const parse = window_shape.parse;
    const cut: Alike = .{ .outline = (try parse("0 10, 20 0, -0 0, -0 -0, 0 -0")).? };
    const box: scroll.Box = .{ .x = 0, .y = 0, .width = 400, .height = 300 };
    const key: Key = .{ .id = 1 };
    try std.testing.expectEqual(Span{ .from = 10, .to = 300 }, cut.edge(key, box, .left).?);
    try std.testing.expectEqual(Span{ .from = 20, .to = 400 }, cut.edge(key, box, .top).?);
    try std.testing.expectEqual(Span{ .from = 0, .to = 300 }, cut.edge(key, box, .right).?);
    // Slanted all the way: the point on the edge is no straight part.
    const slanted: Alike = .{ .outline = (try parse("20 0, -0 0, -0 -0, 0 -0")).? };
    try std.testing.expect(slanted.edge(key, box, .left) == null);
    const notched: Alike = .{ .outline = (try parse("0 0, -0 0, -0 40, -10 50, -10 60, -0 70, -0 -0, 0 -0")).? };
    try std.testing.expectEqual(Span{ .from = 70, .to = 300 }, notched.edge(key, box, .right).?);
}

test "scrolling resize follows the facing edge for columns and stacked neighbors" {
    const first: Key = .{ .id = 1 };
    const second: Key = .{ .id = 2 };
    const sibling: Key = .{ .id = 3 };
    const outside: Key = .{ .id = 4 };
    const allocator = std.testing.allocator;
    var strip: Strip = .{};
    defer strip.deinit(allocator);
    const members = [_]scroll.Member{ .{ .key = first }, .{ .key = sibling }, .{ .key = second }, .{ .key = outside } };
    try strip.sync(allocator, &members, .{ .x = 0, .y = 0, .width = 1350, .height = 900 }, 0, .{ .border_seams = true });
    try std.testing.expect(try strip.consume(allocator, sibling, .before));
    var seam: Seam = .{ .first = first, .second = second, .along = true, .first_size = 0, .second_size = 0 };
    try std.testing.expectEqual(Edge.right, movingEdge(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.right, movingEdge(&strip, seam, sibling).?);
    try std.testing.expectEqual(Edge.left, movingEdge(&strip, seam, second).?);
    try std.testing.expect(movingEdge(&strip, seam, outside) == null);
    strip.direction = .vertical;
    try std.testing.expectEqual(Edge.bottom, movingEdge(&strip, seam, sibling).?);
    try std.testing.expectEqual(Edge.top, movingEdge(&strip, seam, second).?);
    seam.along = false;
    seam.second = sibling;
    try std.testing.expectEqual(Edge.right, movingEdge(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.left, movingEdge(&strip, seam, sibling).?);
    try std.testing.expect(movingEdge(&strip, seam, second) == null);
    strip.direction = .horizontal;
    try std.testing.expectEqual(Edge.bottom, movingEdge(&strip, seam, first).?);
    try std.testing.expectEqual(Edge.top, movingEdge(&strip, seam, sibling).?);
}
