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
