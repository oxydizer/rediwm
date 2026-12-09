//! Shared terminal selection gestures. Endpoints are absolute buffer rows
//! and cell boundaries, so the anchor stays put while the viewport scrolls.
const std = @import("std");
const input = @import("ui").input;
const model = @import("model.zig");
const tc = model.c;
const Point = model.Point;
const Selection = model.Selection;

pub const Grid = struct {
    x: f64,
    y: f64,
    cell_w: f64,
    cell_h: f64,
    height: f64,

    pub fn point(self: Grid, session: *tc.FT, x: f64, y: f64) Point {
        const row = cellIndex(y - self.y, self.cell_h, tc.ft_rows(session) - 1);
        const col = cellIndex(x - self.x, self.cell_w, tc.ft_cols(session));
        return .{ .line = tc.ft_line(session) - tc.ft_offset(session) + row, .col = col };
    }
};

fn cellIndex(offset: f64, size: f64, last: i32) i32 {
    return @intFromFloat(std.math.clamp(@floor(offset / size), 0, @as(f64, @floatFromInt(last))));
}

const Mode = enum { character, word, line };
const Click = struct { point: Point, x: f64, y: f64, time: i64, count: u8 };
const scroll_interval_ms = 40;

pub const Drag = struct {
    active: bool = false,
    deadline: ?i64 = null,
    click: ?Click = null,
    base: Selection = undefined,
    mode: Mode = .character,

    pub fn begin(self: *Drag, session: *tc.FT, previous: ?Selection, point: Point, x: f64, y: f64, shift: bool, now: i64) Selection {
        self.active = true;
        self.deadline = null;
        if (shift) {
            self.click = null;
            if (previous) |old| {
                const bounds = old.ordered();
                const anchor = if (point.lessThan(bounds[0])) bounds[1] else if (bounds[1].lessThan(point)) bounds[0] else old.anchor;
                self.base = .{ .anchor = anchor, .end = anchor };
                self.mode = .character;
                return .{ .anchor = anchor, .end = boundary(session, point) };
            }
        }
        var count: u8 = 1;
        if (!shift) if (self.click) |click| {
            if (now - click.time <= input.multi_click_ms and click.point.line == point.line and nearby(click, x, y))
                count = click.count % 3 + 1;
        };
        if (!shift) self.click = .{ .point = point, .x = x, .y = y, .time = now, .count = count };
        self.mode = switch (count) {
            2 => .word,
            3 => .line,
            else => .character,
        };
        self.base = range(session, point, self.mode);
        return self.base;
    }

    pub fn move(self: *Drag, session: *tc.FT, grid: Grid, x: f64, y: f64, now: i64) Selection {
        if (self.click) |click| if (!nearby(click, x, y)) {
            self.click = null;
        };
        self.armScroll(scrollLines(session, grid, y), now);
        return self.extended(session, grid.point(session, x, y));
    }

    /// Advance by one step when the pointer is held beyond the viewport.
    pub fn step(self: *Drag, session: *tc.FT, grid: Grid, x: f64, y: f64, now: i64) ?Selection {
        if (!self.active or now < (self.deadline orelse return null)) return null;
        self.deadline = null;
        const lines = scrollLines(session, grid, y);
        if (lines == 0) return null;
        tc.ft_scroll(session, lines);
        self.armScroll(scrollLines(session, grid, y), now);
        return self.extended(session, grid.point(session, x, y));
    }

    pub fn finish(self: *Drag) void {
        self.active = false;
        self.deadline = null;
    }

    pub fn cancel(self: *Drag) void {
        self.finish();
        self.click = null;
    }

    fn armScroll(self: *Drag, lines: i32, now: i64) void {
        if (lines == 0) self.deadline = null else if (self.deadline == null) {
            self.deadline = now + scroll_interval_ms;
        }
    }

    fn extended(self: Drag, session: *tc.FT, point: Point) Selection {
        const target = range(session, point, self.mode);
        if (target.anchor.lessThan(self.base.anchor)) return .{ .anchor = self.base.end, .end = target.anchor };
        return .{ .anchor = self.base.anchor, .end = if (self.base.end.lessThan(target.end)) target.end else self.base.end };
    }
};

fn nearby(click: Click, x: f64, y: f64) bool {
    return @abs(x - click.x) <= input.multi_click_slop and @abs(y - click.y) <= input.multi_click_slop;
}

fn scrollLines(session: *tc.FT, grid: Grid, y: f64) i32 {
    if (tc.ft_alternate(session) or grid.height <= 0) return 0;
    const bottom = grid.y + grid.height;
    const offset = tc.ft_offset(session);
    if (y < grid.y and offset < tc.ft_history(session)) return scrollStep(grid.y - y, grid.cell_h);
    if (y >= bottom and offset > 0) return -scrollStep(y - bottom, grid.cell_h);
    return 0;
}

fn scrollStep(distance: f64, cell_h: f64) i32 {
    return @intFromFloat(std.math.clamp(@ceil(distance / cell_h), 1, 8));
}

fn cell(session: *tc.FT, point: Point) ?tc.FT_Cell {
    var result: tc.FT_Cell = undefined;
    return if (tc.ft_cell_at(session, point.line, point.col, &result)) result else null;
}

fn boundary(session: *tc.FT, point: Point) Point {
    if (cell(session, point)) |found| if (found.width == 0 and point.col > 0) return .{ .line = point.line, .col = point.col - 1 };
    return point;
}

fn range(session: *tc.FT, point: Point, mode: Mode) Selection {
    return switch (mode) {
        .character => blk: {
            const snapped = boundary(session, point);
            break :blk .{ .anchor = snapped, .end = snapped };
        },
        .word => word(session, point),
        .line => line(session, point.line),
    };
}

fn line(session: *tc.FT, row: i64) Selection {
    const oldest = tc.ft_line(session) - tc.ft_history(session);
    var first = row;
    var last = row;
    while (first > oldest and tc.ft_wrapped_at(session, first - 1)) first -= 1;
    while (tc.ft_wrapped_at(session, last)) last += 1;
    return .{ .anchor = .{ .line = first, .col = 0 }, .end = .{ .line = last, .col = tc.ft_cols(session) } };
}

const WordClass = enum { space, word, punctuation };
fn wordClass(char: u32) WordClass {
    return switch (char) {
        0, ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => .space,
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
        else => if (char < 0x80) .punctuation else .word,
    };
}

fn previousGlyph(session: *tc.FT, point: Point) ?Point {
    if (point.col > 0) return boundary(session, .{ .line = point.line, .col = point.col - 1 });
    if (!tc.ft_wrapped_at(session, point.line - 1)) return null;
    var prev: Point = .{ .line = point.line - 1, .col = tc.ft_cols(session) - 1 };
    // A wide glyph that did not fit can leave a single unprinted cell at
    // the end of the preceding row.
    if (cell(session, point).?.width == 2 and cell(session, prev).?.chars[0] == 0) prev.col -= 1;
    return boundary(session, prev);
}

fn nextGlyph(session: *tc.FT, point: Point, width: u8) ?Point {
    const cols = tc.ft_cols(session);
    const following: Point = .{ .line = point.line + 1, .col = 0 };
    const next: Point = .{ .line = point.line, .col = point.col + width };
    if (tc.ft_wrapped_at(session, point.line)) {
        if (next.col == cols) return following;
        if (next.col == cols - 1 and cell(session, next).?.chars[0] == 0 and cell(session, following).?.width == 2)
            return following;
    }
    return if (next.col < cols) next else null;
}

fn word(session: *tc.FT, point: Point) Selection {
    const snapped = boundary(session, .{ .line = point.line, .col = @min(point.col, tc.ft_cols(session) - 1) });
    const hit = cell(session, snapped) orelse return .{ .anchor = snapped, .end = snapped };
    const class = wordClass(hit.chars[0]);
    var first = snapped;
    var last = snapped;
    var width = @max(1, hit.width);
    if (class != .punctuation) {
        while (previousGlyph(session, first)) |prev| {
            const item = cell(session, prev) orelse break;
            if (wordClass(item.chars[0]) != class) break;
            first = prev;
        }
        while (nextGlyph(session, last, width)) |next| {
            const item = cell(session, next) orelse break;
            if (wordClass(item.chars[0]) != class) break;
            last = next;
            width = @max(1, item.width);
        }
    }
    last.col += @max(1, width);
    return .{ .anchor = first, .end = last };
}
