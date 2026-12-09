//! A tab compared side by side with another version of its text (Files' Git
//! View "View changes": the committed version). The tab's document stays the
//! editable right pane; this holds the old text for the left pane, keeps the
//! line diff current with the document's revision, and says how the two
//! panes line up.
//!
//! Alignment is padding. Unchanged lines are the same text at the same wrap
//! width, so they are already equally tall. In a change (a hunk: old lines
//! `a..a+a_len` against new lines `b..b+b_len`), the shorter side is padded
//! to the taller one's height: the right pane by a gap on one of its lines
//! (`rightGap`), the left pane by blank space after the hunk's old lines.
//! Heights come from the caller, who lays the lines out.

const std = @import("std");
const diff = @import("../diff/mod.zig");

pub const Compare = struct {
    /// The other version: the left pane. Owned.
    old: []u8,
    /// What it is, for the header ("main (abc1234)"). Owned.
    label: []u8,
    /// Against the document as of `revision`; null until the first refresh
    /// or when the texts are too different to diff within the cost limit.
    result: ?diff.Diff = null,
    revision: ?usize = null,
    allocator: std.mem.Allocator,
    /// Each hunk's padding, as the view last measured it (`compare_view.zig`);
    /// valid for `gaps_revision` and the layouts' `gaps_epoch`.
    gaps: std.AutoHashMapUnmanaged(usize, Gap) = .empty,
    gaps_revision: ?usize = null,
    gaps_epoch: usize = 0,
    /// Changed bytes of paired lines, by new line (`words`); for `words_revision`.
    word_cache: std.AutoHashMapUnmanaged(usize, diff.words.Words) = .empty,
    words_revision: ?usize = null,
    /// A selection in the old pane, as byte offsets into `old` (read-only:
    /// it is only copied). Null when there is none.
    sel_anchor: ?usize = null,
    sel_head: usize = 0,

    /// Most work one refresh may do (Myers' D): past it the diff is coarse
    /// but correct, and typing in a huge, very different file stays smooth.
    pub const max_cost: usize = 1 << 16;

    pub fn init(allocator: std.mem.Allocator, old: []const u8, label: []const u8) !*Compare {
        const self = try allocator.create(Compare);
        errdefer allocator.destroy(self);
        const owned_old = try allocator.dupe(u8, old);
        errdefer allocator.free(owned_old);
        self.* = .{ .old = owned_old, .label = try allocator.dupe(u8, label), .allocator = allocator };
        return self;
    }

    pub fn deinit(self: *Compare) void {
        self.gaps.deinit(self.allocator);
        self.clearWords();
        self.word_cache.deinit(self.allocator);
        if (self.result) |*result| result.deinit(self.allocator);
        self.allocator.free(self.old);
        self.allocator.free(self.label);
        self.allocator.destroy(self);
    }

    /// Diffs against `text` if it changed since the last refresh. Keeps the
    /// previous result when out of memory.
    pub fn refresh(self: *Compare, text: []const u8, revision: usize) void {
        if (self.revision == revision and self.result != null) return;
        const next = diff.lines.diff(self.allocator, self.old, text, .{ .max_cost = max_cost }) catch return;
        if (self.result) |*result| result.deinit(self.allocator);
        self.result = next;
        self.revision = revision;
    }

    fn clearWords(self: *Compare) void {
        var iterator = self.word_cache.valueIterator();
        while (iterator.next()) |w| w.deinit(self.allocator);
        self.word_cache.clearRetainingCapacity();
    }

    /// The old pane's selection, ordered; null when empty.
    pub fn oldSelection(self: *const Compare) ?[2]usize {
        const anchor = self.sel_anchor orelse return null;
        if (anchor == self.sel_head) return null;
        return .{ @min(anchor, self.sel_head), @max(anchor, self.sel_head) };
    }

    /// Lines longer than this are not compared word by word.
    pub const max_word_line: usize = 4096;

    /// The changed bytes of new line `line` and the old line paired with it
    /// (the k-th line of a change on each side), relative to each line's
    /// start; null for a line with no pair. Computed once per revision.
    pub fn words(self: *Compare, text: []const u8, line: usize) ?*const diff.words.Words {
        const result = self.result orelse return null;
        if (self.words_revision != self.revision) {
            self.clearWords();
            self.words_revision = self.revision;
        }
        if (self.word_cache.getPtr(line)) |w| return w;
        const h = result.hunks[self.hunkAt(line) orelse return null];
        const k = line - h.b;
        if (k >= h.a_len) return null;
        const old = result.a_lines[h.a + k].content(self.old);
        const new = result.b_lines[line].content(text);
        if (old.len > max_word_line or new.len > max_word_line) return null;
        const found = diff.words.diff(self.allocator, old, new, .{}) catch return null;
        self.word_cache.put(self.allocator, line, found) catch {
            var w = found;
            w.deinit(self.allocator);
            return null;
        };
        return self.word_cache.getPtr(line);
    }

    pub fn hunks(self: *const Compare) []const diff.Hunk {
        return if (self.result) |result| result.hunks else &.{};
    }

    /// The hunk holding new line `line`, or, for a hunk that added nothing,
    /// the one placed right before it; null for an unchanged line.
    pub fn hunkAt(self: *const Compare, line: usize) ?usize {
        const list = self.hunks();
        // First hunk whose end is past `line`.
        var low: usize = 0;
        var high: usize = list.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (list[mid].b + list[mid].b_len <= line) low = mid + 1 else high = mid;
        }
        if (low < list.len and list[low].b <= line and line < list[low].b + list[low].b_len) return low;
        return null;
    }

    /// The old line an unchanged new line shows beside it, or null inside a
    /// change. Lines before the first hunk and between hunks shift by the
    /// hunks before them.
    pub fn oldLineOf(self: *const Compare, line: usize) ?usize {
        if (self.hunkAt(line) != null) return null;
        var shift: isize = 0;
        for (self.hunks()) |h| {
            if (h.b > line) break;
            shift += @as(isize, @intCast(h.a_len)) - @as(isize, @intCast(h.b_len));
        }
        const old: isize = @as(isize, @intCast(line)) + shift;
        return if (old >= 0) @intCast(old) else null;
    }
};

/// Where the right pane's padding for a hunk goes, and how much each pane
/// gets, from the heights of the hunk's old and new lines.
pub const Gap = struct {
    /// New line the right pane's padding sits on.
    line: usize,
    /// Above that line (a hunk that added nothing pads before the line that
    /// follows it), else below it.
    above: bool,
    right_px: f64,
    left_px: f64,
};

/// `new_lines` is the new text's line count. A hunk that added nothing at the
/// very end pads below the last line; in an empty new text there is no line
/// to pad, and the gap is on line 0 above.
pub fn gapFor(h: diff.Hunk, old_px: f64, new_px: f64, new_lines: usize) Gap {
    const tall = @max(old_px, new_px);
    var gap: Gap = .{ .line = 0, .above = true, .right_px = tall - new_px, .left_px = tall - old_px };
    if (h.b_len > 0) {
        gap.line = h.b + h.b_len - 1;
        gap.above = false;
    } else if (h.b < new_lines) {
        gap.line = h.b;
        gap.above = true;
    } else if (new_lines > 0) {
        gap.line = new_lines - 1;
        gap.above = false;
    }
    return gap;
}

test "lines map across changes, and changes are found by new line" {
    const old = "a\nb\nc\nd\ne\n";
    const new = "a\nB\nc\nx\ny\nd\n";
    const cmp = try Compare.init(std.testing.allocator, old, "main (abc1234)");
    defer cmp.deinit();
    cmp.refresh(new, 1);
    // a | b->B | c | +x +y | d | -e
    try std.testing.expectEqual(@as(?usize, 0), cmp.oldLineOf(0));
    try std.testing.expect(cmp.hunkAt(1) != null);
    try std.testing.expectEqual(@as(?usize, null), cmp.oldLineOf(1));
    try std.testing.expectEqual(@as(?usize, 2), cmp.oldLineOf(2));
    try std.testing.expect(cmp.hunkAt(3) != null and cmp.hunkAt(4) == cmp.hunkAt(3));
    try std.testing.expectEqual(@as(?usize, 3), cmp.oldLineOf(5));
    // The same revision is not diffed again; a new one is.
    const before = cmp.result.?.hunks.ptr;
    cmp.refresh(new, 1);
    try std.testing.expectEqual(before, cmp.result.?.hunks.ptr);
    cmp.refresh(old, 2);
    try std.testing.expectEqual(@as(usize, 0), cmp.hunks().len);
    try std.testing.expectEqual(@as(?usize, 4), cmp.oldLineOf(4));
}

test "the shorter side of a change is padded to the taller" {
    // Changed: two old lines (40 px) against one new (20 px): the right pane
    // pads 20 px below the new line.
    const changed = gapFor(.{ .a = 3, .a_len = 2, .b = 3, .b_len = 1 }, 40, 20, 10);
    try std.testing.expectEqual(Gap{ .line = 3, .above = false, .right_px = 20, .left_px = 0 }, changed);
    // Added three lines: the left pane pads; the right needs nothing.
    const added = gapFor(.{ .a = 5, .a_len = 0, .b = 5, .b_len = 3 }, 0, 60, 10);
    try std.testing.expectEqual(Gap{ .line = 7, .above = false, .right_px = 0, .left_px = 60 }, added);
    // Deleted: padding above the line that follows the deletion...
    const deleted = gapFor(.{ .a = 2, .a_len = 2, .b = 4, .b_len = 0 }, 40, 0, 10);
    try std.testing.expectEqual(Gap{ .line = 4, .above = true, .right_px = 40, .left_px = 0 }, deleted);
    // ...below the last line when it was at the end...
    try std.testing.expectEqual(Gap{ .line = 9, .above = false, .right_px = 40, .left_px = 0 }, gapFor(.{ .a = 10, .a_len = 2, .b = 10, .b_len = 0 }, 40, 0, 10));
    // ...and above line 0 of an emptied file.
    try std.testing.expectEqual(Gap{ .line = 0, .above = true, .right_px = 40, .left_px = 0 }, gapFor(.{ .a = 0, .a_len = 2, .b = 0, .b_len = 0 }, 40, 0, 0));
}

test "paired lines of a change are compared word by word" {
    const cmp = try Compare.init(std.testing.allocator, "keep\nconst total = 1;\nold only\n", "keep\nconst sum = 1;\n");
    defer cmp.deinit();
    const text = "keep\nconst sum = 1;\n";
    cmp.refresh(text, 1);
    // Line 1 pairs with old line 1: only the name differs.
    const w = cmp.words(text, 1).?;
    try std.testing.expectEqualStrings("total", "const total = 1;"[w.a[0].start..][0..w.a[0].len]);
    try std.testing.expectEqualStrings("sum", "const sum = 1;"[w.b[0].start..][0..w.b[0].len]);
    // Unchanged lines have none.
    try std.testing.expect(cmp.words(text, 0) == null);
}
