//! Search of a terminal's screen and scrollback. A match is a cell range on
//! one logical line: rows joined by wrapping, not by a newline. The alternate
//! screen has no scrollback of its own, so only its visible rows are searched.
//!
//! Uppercase or titlecase queries match exactly. Otherwise use Unicode
//! case folding, keeping accents and mapping expansions back to their cells.
const std = @import("std");
const model = @import("model.zig");
const tc = model.c;

pub const Span = struct {
    start: model.Point,
    /// Exclusive, in the same way as a selection.
    end: model.Point,

    pub fn contains(self: Span, line: i64, col: i32) bool {
        return (line > self.start.line or (line == self.start.line and col >= self.start.col)) and
            (line < self.end.line or (line == self.end.line and col < self.end.col));
    }
};

pub const Place = struct {
    span: Span,
    /// 1-based position among the matches.
    index: u32,
    total: u32,
};

/// `.keep` stays on `current` when it still matches, otherwise the first
/// match on or below `viewport`. `.next` and `.previous` move, wrapping.
pub const Choice = enum { keep, next, previous };

const Cell = struct { line: i64, col: i32, width: i32 };
const Hit = struct { span: Span, index: u32 };

pub const Scratch = struct {
    text: std.ArrayList(u8) = .empty,
    map: std.ArrayList(Cell) = .empty,
    needle: std.ArrayList(u8) = .empty,
    built_start: i64 = -1,
    built_end: i64 = -1,
    built_cols: i32 = -1,
    built_ignore_case: bool = false,
    /// Case folding of the cached line. The query's folding is
    /// `built_ignore_case`, which changes before the line is reused.
    line_ignore: bool = false,
    session: ?*tc.FT = null,

    pub fn deinit(self: *Scratch, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
        self.map.deinit(allocator);
        self.needle.deinit(allocator);
    }

    pub fn invalidate(self: *Scratch) void {
        self.built_start = -1;
        self.session = null;
    }
};

const Bounds = struct { first: i64, last: i64 };

fn bounds(session: *tc.FT) Bounds {
    const top = tc.ft_line(session);
    const rows: i64 = tc.ft_rows(session);
    if (tc.ft_alternate(session)) return .{ .first = top, .last = top + rows };
    return .{ .first = top - tc.ft_history(session), .last = top + rows };
}

// Unlike ui.fold (filename matching), terminal search preserves accents.
extern fn g_unichar_isupper(u32) c_int;
extern fn g_unichar_istitle(u32) c_int;
extern fn g_utf8_casefold([*]const u8, isize) [*:0]u8;
extern fn g_free(?*anyopaque) void;

fn ignoreCase(query: []const u8) bool {
    const view = std.unicode.Utf8View.init(query) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |char| {
        if (g_unichar_isupper(char) != 0 or g_unichar_istitle(char) != 0) return false;
    }
    return true;
}

fn appendText(allocator: std.mem.Allocator, dest: *std.ArrayList(u8), bytes: []const u8, ignore_case: bool) !void {
    if (!ignore_case) return dest.appendSlice(allocator, bytes);
    if (bytes.len == 1 and bytes[0] < 128) return dest.append(allocator, std.ascii.toLower(bytes[0]));
    const folded = g_utf8_casefold(bytes.ptr, @intCast(bytes.len));
    defer g_free(folded);
    try dest.appendSlice(allocator, std.mem.span(folded));
}

fn same(first: Span, second: Span) bool {
    return first.start.line == second.start.line and first.start.col == second.start.col and first.end.line == second.end.line and first.end.col == second.end.col;
}

fn logicalStart(session: *tc.FT, line: i64) i64 {
    const first = bounds(session).first;
    var start = line;
    var guard: i32 = 0;
    while (start > first and tc.ft_wrapped_at(session, start - 1)) {
        start -= 1;
        guard += 1;
        if (guard > 8192) break;
    }
    return start;
}

fn prepare(allocator: std.mem.Allocator, scratch: *Scratch, query: []const u8) !bool {
    if (query.len == 0) return false;
    scratch.needle.clearRetainingCapacity();
    scratch.built_ignore_case = ignoreCase(query);
    try appendText(allocator, &scratch.needle, query, scratch.built_ignore_case);
    return scratch.needle.items.len != 0;
}

fn appendBytes(allocator: std.mem.Allocator, scratch: *Scratch, bytes: []const u8, line: i64, col: i32, width: i32) !void {
    const before = scratch.text.items.len;
    try appendText(allocator, &scratch.text, bytes, scratch.built_ignore_case);
    const cells = try scratch.map.addManyAsSlice(allocator, scratch.text.items.len - before);
    @memset(cells, .{ .line = line, .col = col, .width = width });
}

fn appendCell(allocator: std.mem.Allocator, scratch: *Scratch, line: i64, col: i32, cell: tc.FT_Cell) !void {
    const width: i32 = @max(1, cell.width);
    if (cell.chars[0] == 0 or cell.chars[0] == 0x10eeee) {
        try appendBytes(allocator, scratch, " ", line, col, width);
        return;
    }
    var encoded: [4]u8 = undefined;
    for (cell.chars) |char| {
        if (char == 0 or char == std.math.maxInt(u32)) break;
        const len = std.unicode.utf8Encode(@intCast(char), &encoded) catch continue;
        try appendBytes(allocator, scratch, encoded[0..len], line, col, width);
    }
}

fn ensureLine(allocator: std.mem.Allocator, session: *tc.FT, line: i64, scratch: *Scratch) !void {
    const start = logicalStart(session, line);
    const cols = tc.ft_cols(session);
    if (scratch.session == session and scratch.built_start == start and scratch.built_cols == cols and scratch.line_ignore == scratch.built_ignore_case) return;
    scratch.text.clearRetainingCapacity();
    scratch.map.clearRetainingCapacity();
    const limit = bounds(session).last;
    var cursor = start;
    while (cursor < limit) {
        var col: i32 = 0;
        while (col < cols) {
            var cell: tc.FT_Cell = undefined;
            if (!tc.ft_cell_at(session, cursor, col, &cell)) break;
            if (cell.width == 0) {
                col += 1;
                continue;
            }
            try appendCell(allocator, scratch, cursor, col, cell);
            col += widthOf(cell);
        }
        const wrapped = tc.ft_wrapped_at(session, cursor);
        cursor += 1;
        if (!wrapped) break;
    }
    scratch.session = session;
    scratch.built_start = start;
    scratch.built_end = cursor;
    scratch.built_cols = cols;
    scratch.line_ignore = scratch.built_ignore_case;
}

fn widthOf(cell: tc.FT_Cell) i32 {
    return @max(1, cell.width);
}

fn spanAt(scratch: *const Scratch, begin: usize, end: usize) Span {
    const first = scratch.map.items[begin];
    const last = scratch.map.items[end - 1];
    return .{
        .start = .{ .line = first.line, .col = first.col },
        .end = .{ .line = last.line, .col = last.col + last.width },
    };
}

const Found = struct {
    total: u32 = 0,
    first: ?Hit = null,
    last: ?Hit = null,
    next_after: ?Hit = null,
    prev_before: ?Hit = null,
    preferred: ?Hit = null,
    viewport_hit: ?Hit = null,
};

fn consider(found: *Found, span: Span, current: ?Span, viewport: i64) void {
    // Both s characters of a folded ß select the same cell.
    if (found.last) |last| if (same(last.span, span)) return;
    found.total += 1;
    const hit = Hit{ .span = span, .index = found.total };
    if (found.first == null) found.first = hit;
    found.last = hit;
    if (current) |kept| {
        if (same(kept, span)) found.preferred = hit;
        if (kept.start.lessThan(span.start) and found.next_after == null) found.next_after = hit;
        if (span.start.lessThan(kept.start)) found.prev_before = hit;
    }
    if (found.viewport_hit == null and span.start.line >= viewport) found.viewport_hit = hit;
}

fn eachOnLine(found: *Found, scratch: *const Scratch, current: ?Span, viewport: i64) void {
    const needle = scratch.needle.items;
    if (needle.len == 0 or scratch.map.items.len < needle.len) return;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, scratch.text.items, from, needle)) |pos| {
        const end = pos + needle.len;
        if (end > scratch.map.items.len) break;
        consider(found, spanAt(scratch, pos, end), current, viewport);
        from = end;
    }
}

fn walk(allocator: std.mem.Allocator, session: *tc.FT, query: []const u8, current: ?Span, viewport: i64, scratch: *Scratch) !Found {
    var found: Found = .{};
    if (!try prepare(allocator, scratch, query)) return found;
    scratch.invalidate();
    const range = bounds(session);
    var line = range.first;
    while (line < range.last) {
        try ensureLine(allocator, session, line, scratch);
        eachOnLine(&found, scratch, current, viewport);
        const next = scratch.built_end;
        if (next <= line) break;
        line = next;
    }
    return found;
}

pub fn place(allocator: std.mem.Allocator, session: *tc.FT, query: []const u8, current: ?Span, viewport: i64, choice: Choice, scratch: *Scratch) !?Place {
    const found = try walk(allocator, session, query, current, viewport, scratch);
    const hit: ?Hit = switch (choice) {
        .next => found.next_after orelse found.first,
        .previous => found.prev_before orelse found.last,
        .keep => found.preferred orelse found.viewport_hit orelse found.first,
    };
    return if (hit) |chosen| .{ .span = chosen.span, .index = chosen.index, .total = found.total } else null;
}

/// Columns of one screen row. 1 is a match, 2 is `current`.
pub fn markRow(allocator: std.mem.Allocator, session: *tc.FT, query: []const u8, line: i64, current: ?Span, scratch: *Scratch, marks: []u2) !void {
    @memset(marks, 0);
    if (!try prepare(allocator, scratch, query)) return;
    try ensureLine(allocator, session, line, scratch);
    const needle = scratch.needle.items;
    if (needle.len == 0) return;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, scratch.text.items, from, needle)) |pos| {
        const end = pos + needle.len;
        if (end > scratch.map.items.len) break;
        const span = spanAt(scratch, pos, end);
        const kind: u2 = if (current) |kept| (if (same(kept, span)) 2 else 1) else 1;
        var index = pos;
        while (index < end) : (index += 1) {
            const cell = scratch.map.items[index];
            if (cell.line != line) continue;
            const col: usize = @intCast(cell.col);
            if (col < marks.len and marks[col] < kind) marks[col] = kind;
        }
        from = end;
    }
}

/// Scroll offset that puts `target` on screen, `margin` rows below the top
/// when it is not already in the clear area. `screen_top` is `ft_line`.
pub fn revealOffset(target: i64, screen_top: i64, rows: i32, history: i32, offset: i32, margin: i32) i32 {
    if (rows <= 0) return 0;
    const pad: i32 = if (margin < 0 or margin >= rows) 0 else margin;
    const visible_top = screen_top - @as(i64, offset);
    const visible_bottom = visible_top + rows;
    if (target >= visible_top + pad and target < visible_bottom) return offset;
    const wanted = screen_top - (target - pad);
    return @intCast(std.math.clamp(wanted, 0, @as(i64, history)));
}

const testing = std.testing;

fn feed(session: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(session, bytes.ptr, bytes.len);
}

fn cellChar(session: *tc.FT, line: i64, col: i32) !u32 {
    var cell: tc.FT_Cell = undefined;
    try testing.expect(tc.ft_cell_at(session, line, col, &cell));
    return cell.chars[0];
}

test "search finds scrollback, wraps a match and ignores ASCII case" {
    const session = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(session);
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    feed(session, "before\r\nNEEDLE\r\n");
    for (0..8) |_| feed(session, "~\r\n");
    const viewport = tc.ft_line(session);
    const found = (try place(testing.allocator, session, "needle", null, viewport, .keep, &scratch)).?;
    try testing.expectEqual(@as(u32, 1), found.total);
    try testing.expectEqual(@as(u32, 'N'), try cellChar(session, found.span.start.line, found.span.start.col));
    try testing.expect(found.span.start.line < viewport);
    try testing.expectEqual(found.span.start.col + 6, found.span.end.col);

    feed(session, "needle\r\n");
    const again = (try place(testing.allocator, session, "needle", found.span, viewport, .next, &scratch)).?;
    try testing.expectEqual(@as(u32, 2), again.total);
    try testing.expectEqual(@as(u32, 2), again.index);
    const wrapped = (try place(testing.allocator, session, "needle", again.span, viewport, .next, &scratch)).?;
    try testing.expectEqual(found.span.start.line, wrapped.span.start.line);
    const back = (try place(testing.allocator, session, "needle", wrapped.span, viewport, .previous, &scratch)).?;
    try testing.expectEqual(again.span.start.line, back.span.start.line);

    try testing.expect((try place(testing.allocator, session, "Needle", null, viewport, .keep, &scratch)) == null);
    try testing.expect((try place(testing.allocator, session, "hel\nlo", null, viewport, .keep, &scratch)) == null);
}

test "search joins a wrapped line and does not cross a newline" {
    const session = tc.ft_new(3, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(session);
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    feed(session, "helloWRAP\r\nno\r\npe");
    const found = (try place(testing.allocator, session, "WRAP", null, 0, .keep, &scratch)).?;
    try testing.expect(found.span.start.line < found.span.end.line or found.span.end.col > found.span.start.col);
    try testing.expect(tc.ft_wrapped_at(session, found.span.start.line));
    try testing.expectEqual(@as(u32, 'W'), try cellChar(session, found.span.start.line, found.span.start.col));
    try testing.expect((try place(testing.allocator, session, "nope", null, 0, .keep, &scratch)) == null);

    var marks: [8]u2 = undefined;
    try markRow(testing.allocator, session, "WRAP", found.span.start.line, found.span, &scratch, &marks);
    try testing.expectEqual(@as(u2, 2), marks[@intCast(found.span.start.col)]);
}

test "search treats a wide cell as one column and skips the alternate screen's history" {
    const session = tc.ft_new(4, 16) orelse return error.OutOfMemory;
    defer tc.ft_free(session);
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    feed(session, "a界b\r\n");
    const wide = (try place(testing.allocator, session, "a界b", null, 0, .keep, &scratch)).?;
    try testing.expectEqual(@as(i32, 0), wide.span.start.col);
    try testing.expectEqual(@as(i32, 4), wide.span.end.col);
    try testing.expect((try place(testing.allocator, session, "ab", null, 0, .keep, &scratch)) == null);

    feed(session, "HIDDEN\r\n\x1b[?1049h\x1b[Hvisible\r\n");
    try testing.expect(tc.ft_alternate(session));
    try testing.expect((try place(testing.allocator, session, "HIDDEN", null, tc.ft_line(session), .keep, &scratch)) == null);
    const shown = (try place(testing.allocator, session, "visible", null, tc.ft_line(session), .keep, &scratch)).?;
    try testing.expectEqual(@as(u32, 'v'), try cellChar(session, shown.span.start.line, shown.span.start.col));
}

test "reveal offset keeps a visible line and clears the top margin" {
    try testing.expectEqual(@as(i32, 0), revealOffset(10, 0, 20, 100, 0, 3));
    try testing.expectEqual(@as(i32, 12), revealOffset(1, 10, 20, 100, 0, 3));
    try testing.expectEqual(@as(i32, 0), revealOffset(12, 10, 20, 0, 0, 3));
    try testing.expectEqual(@as(i32, 8), revealOffset(5, 10, 8, 40, 2, 3));
}

test "Unicode smart case preserves accents and maps folded expansions to cells" {
    const session = tc.ft_new(3, 24) orelse return error.OutOfMemory;
    defer tc.ft_free(session);
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    feed(session, "Été Straße Σς Яя\r\n");
    const hit = (try place(testing.allocator, session, "strasse", null, 0, .keep, &scratch)).?;
    try testing.expectEqual(@as(i32, 4), hit.span.start.col);
    try testing.expectEqual(@as(i32, 10), hit.span.end.col);
    var marks: [24]u2 = undefined;
    try markRow(testing.allocator, session, "strasse", 0, hit.span, &scratch, &marks);
    try testing.expect(std.mem.allEqual(u2, marks[4..10], 2));
    try testing.expectEqual(@as(u2, 0), marks[10]);
    for ([_][]const u8{ "été", "σσ", "яя" }) |query|
        try testing.expect(try place(testing.allocator, session, query, null, 0, .keep, &scratch) != null);
    for ([_][]const u8{ "ete", "ÉTÉ", "ЯЯ" }) |query|
        try testing.expect(try place(testing.allocator, session, query, null, 0, .keep, &scratch) == null);
    try testing.expectEqual(@as(u32, 2), (try place(testing.allocator, session, "s", null, 0, .keep, &scratch)).?.total);
}
