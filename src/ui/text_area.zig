//! A multi-line text field's geometry: wrapping UTF-8 text into visual
//! lines, the caret's place, moving it by line and finding the offset under
//! the pointer. Storage stays the host's (Files keeps an `Editor`, the editor
//! its own): everything here takes the text and byte offsets. Width comes
//! from a `Measure`, so wrapping matches whatever draws the text; painting
//! is `text_area_paint.zig`.
//!
//! Lines wrap at the last space that fits, or between characters when one
//! word is wider than the field. A '\n' always ends a line; the spaces a
//! wrap breaks at stay at the end of the line they follow.

const std = @import("std");

/// How wide a run of text is, in the units the field is laid out in.
pub const Measure = struct {
    context: *const anyopaque,
    width: *const fn (context: *const anyopaque, text: []const u8) f64,

    pub fn of(self: Measure, text: []const u8) f64 {
        return self.width(self.context, text);
    }
};

/// One visual line: bytes `start..end` of the text, without its '\n'.
pub const Line = struct { start: usize, end: usize };

pub const Layout = struct {
    lines: std.ArrayList(Line) = .empty,
    /// What the lines were computed for; `update` recomputes on a change.
    revision: usize = std.math.maxInt(usize),
    width: f64 = -1,

    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void {
        self.lines.deinit(gpa);
        self.* = .{};
    }

    /// Wraps `text` to `width` unless it already is (same `revision`).
    pub fn update(self: *Layout, gpa: std.mem.Allocator, text: []const u8, revision: usize, width: f64, measure: Measure) !void {
        if (revision == self.revision and width == self.width) return;
        self.lines.clearRetainingCapacity();
        var start: usize = 0;
        while (true) {
            const hard_end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            try self.wrapParagraph(gpa, text, start, hard_end, width, measure);
            if (hard_end == text.len) break;
            start = hard_end + 1;
        }
        self.revision = revision;
        self.width = width;
    }

    /// Splits `text[start..end]` (no '\n' inside) into lines that fit.
    fn wrapParagraph(self: *Layout, gpa: std.mem.Allocator, text: []const u8, start: usize, end: usize, width: f64, measure: Measure) !void {
        var line_start = start;
        while (true) {
            // Bound the search near the visible line. Measuring the whole
            // remaining paragraph for every wrap would shape and cache a
            // quadratic amount of text on the compositor thread.
            const initial_probe_bytes = 32;
            var probe = @min(end, line_start + initial_probe_bytes);
            while (true) {
                while (probe < end and !isBoundary(text, probe)) probe += 1;
                if (line_start != end and measure.of(text[line_start..probe]) > width) break;
                if (probe == end) {
                    try self.lines.append(gpa, .{ .start = line_start, .end = end });
                    return;
                }
                probe = @min(end, probe + (probe - line_start));
            }
            // The longest prefix that fits, at least one character.
            var fit = nextBoundary(text, line_start);
            var low = fit;
            // Keep the existing UTF-8 midpoint sequence. Skip shaping
            // prefixes already known to exceed this line's width.
            var high = end;
            while (low < high) {
                var mid = low + (high - low + 1) / 2;
                while (mid > low and !isBoundary(text, mid)) mid -= 1;
                if (mid == low) break;
                if (mid < probe and measure.of(text[line_start..mid]) <= width) {
                    low = mid;
                    fit = mid;
                } else high = mid - 1;
            }
            // Prefer breaking after the last space in what fits; the spaces
            // stay on this line.
            var cut = fit;
            if (fit < end and text[fit] != ' ') {
                if (std.mem.lastIndexOfScalar(u8, text[line_start..fit], ' ')) |space| {
                    if (space > 0) cut = line_start + space + 1;
                }
            }
            while (cut < end and text[cut] == ' ') cut += 1;
            try self.lines.append(gpa, .{ .start = line_start, .end = cut });
            line_start = cut;
            if (line_start == end) {
                // The text ended in spaces that overflowed: nothing follows.
                return;
            }
        }
    }

    /// The line the caret at `pos` is drawn on. At a wrap the caret belongs
    /// to the next line, at the end of a paragraph to its last line.
    pub fn lineOf(self: *const Layout, pos: usize) usize {
        const lines = self.lines.items;
        var i: usize = 0;
        while (i + 1 < lines.len) : (i += 1) {
            const next = lines[i + 1];
            if (pos < next.start) return i;
            // A '\n' separates them: `pos` at the end of line i is on line i.
            if (pos == next.start and lines[i].end < next.start) return i + 1;
        }
        return lines.len -| 1;
    }

    /// Where the caret at `pos` is drawn: its line and x.
    pub fn caret(self: *const Layout, text: []const u8, pos: usize, measure: Measure) struct { line: usize, x: f64 } {
        const line_index = self.lineOf(pos);
        if (self.lines.items.len == 0) return .{ .line = 0, .x = 0 };
        const lines = self.lines.items[line_index];
        const clamped = std.math.clamp(pos, lines.start, lines.end);
        return .{ .line = line_index, .x = measure.of(text[lines.start..clamped]) };
    }

    /// The offset nearest to `x` on line `line_index`.
    pub fn positionOnLine(self: *const Layout, text: []const u8, line_index: usize, x: f64, measure: Measure) usize {
        if (self.lines.items.len == 0) return 0;
        const lines = self.lines.items[@min(line_index, self.lines.items.len - 1)];
        // A wrapped line's last space belongs to the break: the caret can't
        // sit after it, or it would show at the start of the next line.
        const wrapped = line_index + 1 < self.lines.items.len and self.lines.items[line_index + 1].start == lines.end and lines.end > lines.start;
        const limit = if (wrapped) prevBoundary(text, lines.end) else lines.end;
        var best = lines.start;
        var best_distance = @abs(x);
        var pos = lines.start;
        while (pos < limit) {
            pos = nextBoundary(text, pos);
            const distance = @abs(measure.of(text[lines.start..pos]) - x);
            if (distance > best_distance) break;
            best = pos;
            best_distance = distance;
        }
        return best;
    }

    /// The offset under (`x`, `y`), in field coordinates with lines
    /// `line_height` apart from y = 0.
    pub fn positionAt(self: *const Layout, text: []const u8, x: f64, y: f64, line_height: f64, measure: Measure) usize {
        if (self.lines.items.len == 0) return 0;
        const row: usize = if (y <= 0) 0 else @intFromFloat(@floor(y / line_height));
        return self.positionOnLine(text, @min(row, self.lines.items.len - 1), x, measure);
    }

    /// Moves `pos` `delta` lines up (negative) or down, keeping `goal_x` (the
    /// x the caret had before a run of vertical moves; null starts one).
    /// Past the first or last line it goes to the start or the end.
    pub fn vertical(self: *const Layout, text: []const u8, pos: usize, delta: isize, goal_x: ?f64, measure: Measure) struct { pos: usize, goal_x: f64 } {
        const here = self.caret(text, pos, measure);
        const goal = goal_x orelse here.x;
        const target = @as(isize, @intCast(here.line)) + delta;
        if (target < 0) return .{ .pos = 0, .goal_x = goal };
        if (target >= @as(isize, @intCast(self.lines.items.len))) return .{ .pos = text.len, .goal_x = goal };
        return .{ .pos = self.positionOnLine(text, @intCast(target), goal, measure), .goal_x = goal };
    }

    /// Start and end offsets of the visual line holding `pos` (Home, End).
    pub fn lineBounds(self: *const Layout, text: []const u8, pos: usize) struct { start: usize, end: usize } {
        if (self.lines.items.len == 0) return .{ .start = 0, .end = 0 };
        const index = self.lineOf(pos);
        const lines = self.lines.items[index];
        const wrapped = index + 1 < self.lines.items.len and self.lines.items[index + 1].start == lines.end and lines.end > lines.start;
        return .{ .start = lines.start, .end = if (wrapped) prevBoundary(text, lines.end) else lines.end };
    }
};

/// The scroll offset that keeps a caret on `line` (lines `line_height`
/// apart) inside a view `view_height` tall, moving as little as possible.
pub fn scrollToLine(scroll: f64, line: usize, line_height: f64, view_height: f64, content_lines: usize) f64 {
    const top = @as(f64, @floatFromInt(line)) * line_height;
    var top_line = scroll;
    if (top < top_line) top_line = top;
    if (top + line_height > top_line + view_height) top_line = top + line_height - view_height;
    const max = @max(0, @as(f64, @floatFromInt(content_lines)) * line_height - view_height);
    return std.math.clamp(top_line, 0, max);
}

fn isBoundary(text: []const u8, pos: usize) bool {
    return pos == 0 or pos >= text.len or text[pos] & 0xc0 != 0x80;
}

pub fn nextBoundary(text: []const u8, pos: usize) usize {
    var at = @min(text.len, pos + 1);
    while (at < text.len and text[at] & 0xc0 == 0x80) at += 1;
    return at;
}

pub fn prevBoundary(text: []const u8, pos: usize) usize {
    var at = pos -| 1;
    while (at > 0 and text[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

// Tests measure every character as 10 units wide.
fn tenEach(_: *const anyopaque, text: []const u8) f64 {
    return @floatFromInt(10 * (std.unicode.utf8CountCodepoints(text) catch text.len));
}
const fixed: Measure = .{ .context = undefined, .width = tenEach };

fn expectLines(layout: *const Layout, text: []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, layout.lines.items.len);
    for (layout.lines.items, expected) |line, want| try std.testing.expectEqualStrings(want, text[line.start..line.end]);
}

test "wraps at spaces, breaks long words, keeps hard breaks and empty lines" {
    const gpa = std.testing.allocator;
    var layout: Layout = .{};
    defer layout.deinit(gpa);
    const text = "one two three\n\nsupercalifragilistic end\n";
    // 10 characters per line.
    try layout.update(gpa, text, 1, 100, fixed);
    try expectLines(&layout, text, &.{ "one two ", "three", "", "supercalif", "ragilistic ", "end", "" });
    // Same revision and width: nothing recomputed.
    layout.lines.items[0].end = 1;
    try layout.update(gpa, text, 1, 100, fixed);
    try std.testing.expectEqual(@as(usize, 1), layout.lines.items[0].end);
    try layout.update(gpa, text, 2, 1000, fixed);
    try expectLines(&layout, text, &.{ "one two three", "", "supercalifragilistic end", "" });
}

test "UTF-8 characters are never split" {
    const gpa = std.testing.allocator;
    var layout: Layout = .{};
    defer layout.deinit(gpa);
    const text = "ééééé日本語ü";
    try layout.update(gpa, text, 1, 30, fixed);
    try expectLines(&layout, text, &.{ "ééé", "éé日", "本語ü" });
    for (layout.lines.items) |l| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(text[l.start..l.end]));
    }
}

test "caret lines at wraps and hard breaks, and positions under the pointer" {
    const gpa = std.testing.allocator;
    var layout: Layout = .{};
    defer layout.deinit(gpa);
    const text = "aaaa bbbb\ncc";
    try layout.update(gpa, text, 1, 50, fixed); // "aaaa ", "bbbb", "cc"
    try expectLines(&layout, text, &.{ "aaaa ", "bbbb", "cc" });
    // At the wrap the caret starts the next line.
    try std.testing.expectEqual(@as(usize, 1), layout.lineOf(5));
    // Before the '\n' it ends its own line.
    try std.testing.expectEqual(@as(usize, 1), layout.lineOf(9));
    try std.testing.expectEqual(@as(usize, 2), layout.lineOf(10));
    const end = layout.caret(text, text.len, fixed);
    try std.testing.expectEqual(@as(usize, 2), end.line);
    try std.testing.expectEqual(@as(f64, 20), end.x);

    // Clicks: nearest character boundary; past a wrapped line's end stays
    // before its trailing space.
    try std.testing.expectEqual(@as(usize, 2), layout.positionAt(text, 22, 3, 20, fixed));
    try std.testing.expectEqual(@as(usize, 4), layout.positionAt(text, 500, 3, 20, fixed));
    try std.testing.expectEqual(@as(usize, 9), layout.positionAt(text, 500, 25, 20, fixed));
    try std.testing.expectEqual(@as(usize, 12), layout.positionAt(text, 500, 500, 20, fixed));
    try std.testing.expectEqual(@as(usize, 0), layout.positionAt(text, -5, -5, 20, fixed));
}

test "vertical moves keep their column and stop at the ends" {
    const gpa = std.testing.allocator;
    var layout: Layout = .{};
    defer layout.deinit(gpa);
    const text = "abcdef\nab\nabcdef";
    try layout.update(gpa, text, 1, 1000, fixed);
    // From after "abcde" down to the short line (clamped), then on down
    // back to the goal column.
    var m = layout.vertical(text, 5, 1, null, fixed);
    try std.testing.expectEqual(@as(usize, 9), m.pos);
    m = layout.vertical(text, m.pos, 1, m.goal_x, fixed);
    try std.testing.expectEqual(@as(usize, 15), m.pos);
    try std.testing.expectEqual(@as(usize, text.len), layout.vertical(text, 15, 1, null, fixed).pos);
    try std.testing.expectEqual(@as(usize, 0), layout.vertical(text, 3, -1, null, fixed).pos);
    const bounds = layout.lineBounds(text, 8);
    try std.testing.expectEqual(@as(usize, 7), bounds.start);
    try std.testing.expectEqual(@as(usize, 9), bounds.end);
}

test "scrolling keeps the caret line in view" {
    try std.testing.expectEqual(@as(f64, 0), scrollToLine(0, 2, 20, 100, 10));
    try std.testing.expectEqual(@as(f64, 60), scrollToLine(0, 7, 20, 100, 10));
    try std.testing.expectEqual(@as(f64, 40), scrollToLine(80, 2, 20, 100, 10));
    try std.testing.expectEqual(@as(f64, 100), scrollToLine(500, 9, 20, 100, 10));
}

test "wrapping a long unbroken paste measures only local UTF-8 prefixes" {
    const Probe = struct {
        longest: usize = 0,
        fn width(context: *const anyopaque, text: []const u8) f64 {
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            self.longest = @max(self.longest, text.len);
            std.debug.assert(std.unicode.utf8ValidateSlice(text));
            return tenEach(context, text);
        }
    };
    var probe = Probe{};
    var layout: Layout = .{};
    defer layout.deinit(std.testing.allocator);
    const characters: [512][3]u8 = @splat("雪".*);
    const text = std.mem.asBytes(&characters);
    try layout.update(std.testing.allocator, text, 1, 200, .{ .context = &probe, .width = Probe.width });
    try std.testing.expectEqual(@as(usize, 26), layout.lines.items.len);
    try std.testing.expectEqual(@as(usize, 60), layout.lines.items[0].end);
    try std.testing.expect(probe.longest < 100);
}
