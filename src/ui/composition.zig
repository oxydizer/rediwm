//! A field's text as shown while an input method composes: the composition
//! stands in for the selection, or sits at the caret. The field's own value
//! and selection stay as they are until the method commits.

const std = @import("std");

/// Longest value a shell field shows a composition in. The painter and hit
/// testing share it, so they always agree on what is shown.
pub const field_limit = 4096;

pub const Range = struct { start: usize, end: usize };

pub const Composed = struct {
    /// What the field shows.
    text: []const u8,
    /// The composition inside `text`.
    range: Range,
    /// The method's caret inside `text`.
    cursor: usize,
    /// End, in the field's own value, of what the composition stands in for.
    resume_at: usize,

    /// Null when nothing is being composed, or `buffer` is too small.
    /// `replaced` is the field's selection, empty at the caret without one.
    pub fn init(value: []const u8, replaced: Range, preedit: []const u8, preedit_cursor: usize, buffer: []u8) ?Composed {
        if (preedit.len == 0) return null;
        const start = @min(replaced.start, value.len);
        const end = std.math.clamp(replaced.end, start, value.len);
        const len = value.len - (end - start) + preedit.len;
        if (len > buffer.len) return null;
        const after = start + preedit.len;
        @memcpy(buffer[0..start], value[0..start]);
        @memcpy(buffer[start..after], preedit);
        @memcpy(buffer[after..len], value[end..]);
        return .{
            .text = buffer[0..len],
            .range = .{ .start = start, .end = after },
            .cursor = start + @min(preedit_cursor, preedit.len),
            .resume_at = end,
        };
    }

    /// The offset in the field's own value for one in `text`. Anywhere in the
    /// composition is where it began.
    pub fn valueOffset(self: Composed, shown: usize) usize {
        if (shown < self.range.end) return @min(shown, self.range.start);
        return shown - self.range.end + self.resume_at;
    }
};

/// What one text-input-v3 batch does to a field's own text. Only committed text
/// replaces the selection: a batch that just composes, or deletes around the
/// selection, leaves the selected text alone.
pub const Batch = struct {
    /// Replaced by the committed text.
    first: Range,
    /// Deleted after `first`; empty unless the selection stays between them.
    second: Range = .{ .start = 0, .end = 0 },
    /// The selection survives, moved back by `shift`.
    keeps_selection: bool = false,
    shift: usize = 0,

    /// Null when the batch asks for more text than there is, or part of a
    /// character. `before` and `after` are bytes around `selected`.
    pub fn init(text: []const u8, selected: [2]usize, before: usize, after: usize, committed: usize) ?Batch {
        if (before > selected[0] or after > text.len - selected[1]) return null;
        const start = selected[0] - before;
        const end = selected[1] + after;
        for ([_]usize{ start, end }) |at| if (at < text.len and text[at] & 0xc0 == 0x80) return null;
        if (committed > 0 or selected[0] == selected[1]) return .{ .first = .{ .start = start, .end = end } };
        // The later range first, so the earlier offsets still hold.
        return .{
            .first = .{ .start = selected[1], .end = end },
            .second = .{ .start = start, .end = selected[0] },
            .keeps_selection = true,
            .shift = before,
        };
    }

    /// Applies the batch to an editor with `anchor`, `cursor` and `insert`.
    /// `insert(context, bytes)` replaces its selection. True if text changed.
    /// A refused insertion leaves the selection where it was.
    pub fn apply(self: Batch, editor: anytype, bytes: []const u8, context: anytype, comptime insert: anytype) !bool {
        const anchor = editor.anchor;
        const cursor = editor.cursor;
        errdefer {
            editor.anchor = @min(anchor, editor.text.items.len);
            editor.cursor = @min(cursor, editor.text.items.len);
        }
        var changed = false;
        for ([_]Range{ self.first, self.second }, 0..) |range, i| {
            if (range.start == range.end and (i > 0 or bytes.len == 0)) continue;
            editor.anchor = range.start;
            editor.cursor = range.end;
            try insert(context, if (i == 0) bytes else "");
            changed = true;
        }
        if (self.keeps_selection and changed) {
            editor.anchor = anchor - self.shift;
            editor.cursor = cursor - self.shift;
        }
        return changed;
    }
};

test "only committed text replaces the selection in a text-input batch" {
    const Field = struct {
        text: std.ArrayList(u8) = .empty,
        anchor: usize = 0,
        cursor: usize = 0,

        fn insert(self: *@This(), bytes: []const u8) !void {
            const start = @min(self.anchor, self.cursor);
            try self.text.replaceRange(std.testing.allocator, start, @max(self.anchor, self.cursor) - start, bytes);
            self.anchor = start + bytes.len;
            self.cursor = self.anchor;
        }
    };
    const Case = struct { before: usize = 0, after: usize = 0, commit: []const u8 = "", text: []const u8, selected: [2]usize };
    for ([_]Case{
        .{ .text = "ab 漢 cd", .selected = .{ 6, 3 } },
        .{ .commit = "字x", .text = "ab 字x cd", .selected = .{ 7, 7 } },
        .{ .before = 1, .after = 2, .text = "ab漢d", .selected = .{ 5, 2 } },
        .{ .before = 1, .after = 2, .commit = "x", .text = "abxd", .selected = .{ 3, 3 } },
    }) |case| {
        var field: Field = .{};
        defer field.text.deinit(std.testing.allocator);
        try field.text.appendSlice(std.testing.allocator, "ab 漢 cd");
        // Selected backward: the caret keeps its end.
        field.anchor = 6;
        field.cursor = 3;
        const batch = Batch.init(field.text.items, .{ 3, 6 }, case.before, case.after, case.commit.len).?;
        const changed = try batch.apply(&field, case.commit, &field, Field.insert);
        try std.testing.expectEqualStrings(case.text, field.text.items);
        try std.testing.expectEqual(case.selected, [2]usize{ field.anchor, field.cursor });
        try std.testing.expectEqual(!std.mem.eql(u8, case.text, "ab 漢 cd"), changed);
    }
    try std.testing.expect(Batch.init("ab", .{ 1, 1 }, 2, 0, 0) == null);
    try std.testing.expect(Batch.init("ab", .{ 1, 1 }, 0, 2, 0) == null);
    try std.testing.expect(Batch.init("漢b", .{ 3, 3 }, 1, 0, 0) == null);
}

test "a composition stands in for the selection and maps back around it" {
    var buffer: [32]u8 = undefined;
    const value = "one two three";
    const composed = Composed.init(value, .{ .start = 4, .end = 7 }, "漢字", 3, &buffer).?;
    try std.testing.expectEqualStrings("one 漢字 three", composed.text);
    try std.testing.expectEqualStrings("漢字", composed.text[composed.range.start..composed.range.end]);
    try std.testing.expectEqual(@as(usize, 7), composed.cursor);
    for ([_][2]usize{ .{ 0, 0 }, .{ 4, 4 }, .{ 7, 4 }, .{ 10, 7 }, .{ 11, 8 }, .{ 16, 13 } }) |case|
        try std.testing.expectEqual(case[1], composed.valueOffset(case[0]));

    const at_caret = Composed.init("ab", .{ .start = 1, .end = 1 }, "x", 1, &buffer).?;
    try std.testing.expectEqualStrings("axb", at_caret.text);
    try std.testing.expectEqual(@as(usize, 1), at_caret.valueOffset(1));
    try std.testing.expectEqual(@as(usize, 1), at_caret.valueOffset(2));
    try std.testing.expectEqual(@as(usize, 2), at_caret.valueOffset(3));
    try std.testing.expect(Composed.init("ab", .{ .start = 1, .end = 1 }, "", 0, &buffer) == null);
    try std.testing.expect(Composed.init("ab", .{ .start = 1, .end = 1 }, "x", 0, buffer[0..2]) == null);
}
