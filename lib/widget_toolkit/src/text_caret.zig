//! Caret and selection in UTF-8 byte offsets. The host owns the text,
//! resolves pointer hits and decides when to extend a selection.
const std = @import("std");

pub const TextCaret = struct {
    cursor: usize = 0,
    anchor: ?usize = null,

    pub const Range = struct { start: usize, end: usize };
    pub const Motion = union(enum) { left, right, home, end, hit: usize };

    pub fn selection(self: TextCaret, len: usize) ?Range {
        const anchor = self.anchor orelse return null;
        const cursor = @min(self.cursor, len);
        const other = @min(anchor, len);
        if (anchor == cursor) return null;
        return .{ .start = @min(other, cursor), .end = @max(other, cursor) };
    }

    /// A plain arrow collapses an existing selection to its corresponding
    /// edge. Extending keeps the original anchor even across the cursor.
    pub fn move(self: *TextCaret, text: []const u8, motion: Motion, extend: bool) void {
        const range = self.selection(text.len);
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else {
            self.anchor = null;
        }
        self.cursor = switch (motion) {
            .left => if (!extend and range != null) range.?.start else previous(text, self.cursor),
            .right => if (!extend and range != null) range.?.end else next(text, self.cursor),
            .home => 0,
            .end => text.len,
            .hit => |pos| boundary(text, pos),
        };
    }

    pub fn boundary(text: []const u8, pos: usize) usize {
        var i = @min(pos, text.len);
        while (i > 0 and i < text.len and (text[i] & 0xc0) == 0x80) : (i -= 1) {}
        return i;
    }

    pub fn previous(text: []const u8, pos: usize) usize {
        return boundary(text, pos -| 1);
    }

    pub fn next(text: []const u8, pos: usize) usize {
        if (pos >= text.len) return text.len;
        var i = pos + 1;
        while (i < text.len and (text[i] & 0xc0) == 0x80) : (i += 1) {}
        return i;
    }
};

test "shift crosses the anchor and a plain arrow collapses to either edge" {
    const text = "a雪é!";
    var caret: TextCaret = .{ .cursor = 1 };
    caret.move(text, .left, true);
    try std.testing.expectEqual(@as(?usize, 1), caret.anchor);
    caret.move(text, .right, true);
    try std.testing.expect(caret.selection(text.len) == null);
    caret.move(text, .right, true);
    try std.testing.expectEqualStrings("雪", text[caret.anchor.?..caret.cursor]);
    var left = caret;
    left.move(text, .left, false);
    try std.testing.expectEqual(TextCaret{ .cursor = 1 }, left);
    caret.move(text, .right, false);
    try std.testing.expectEqual(TextCaret{ .cursor = 4 }, caret);
}

test "hits round down to a code point and Home and End retain only extended anchors" {
    const text = "a🌱";
    var caret: TextCaret = .{};
    caret.move(text, .{ .hit = 3 }, false);
    try std.testing.expectEqual(@as(usize, 1), caret.cursor);
    caret.move(text, .end, true);
    try std.testing.expectEqual(TextCaret{ .cursor = text.len, .anchor = 1 }, caret);
    caret.move(text, .home, false);
    try std.testing.expectEqual(TextCaret{}, caret);
    caret.move("", .{ .hit = 99 }, true);
    try std.testing.expect(caret.selection(0) == null);
}

test "a stale anchor past the end still consumes the first plain arrow" {
    var caret: TextCaret = .{ .cursor = 3, .anchor = 4 };
    caret.move("abc", .left, false);
    try std.testing.expectEqual(TextCaret{ .cursor = 3 }, caret);
    caret.move("abc", .left, false);
    try std.testing.expectEqual(TextCaret{ .cursor = 2 }, caret);
}
