const std = @import("std");
const tc = @import("model.zig").c;

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

fn cell(t: *tc.FT, row: i32, col: i32) !tc.FT_Cell {
    var result: tc.FT_Cell = undefined;
    try std.testing.expect(tc.ft_cell(t, row, col, &result));
    return result;
}

fn expectAscii(t: *tc.FT, row: i32, text: []const u8) !void {
    for (text, 0..) |byte, col| {
        try std.testing.expectEqual(@as(u32, byte), (try cell(t, row, @intCast(col))).chars[0]);
    }
}

test "terminal resize rejoins a logical line even if it spans screen and history" {
    const t = tc.ft_new(2, 10) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "abcdefghijKLMNOPQR");
    tc.ft_resize(t, 2, 4);
    try std.testing.expectEqual(@as(c_int, 3), tc.ft_history(t));
    try expectAscii(t, 0, "MNOP");
    try expectAscii(t, 1, "QR");
    const first = tc.ft_line(t) - tc.ft_history(t);
    for (0..4) |row| try std.testing.expect(tc.ft_wrapped_at(t, first + @as(i64, @intCast(row))));

    tc.ft_resize(t, 2, 24);
    try std.testing.expectEqual(@as(c_int, 0), tc.ft_history(t));
    feed(t, "!\r\nnext");
    try expectAscii(t, 0, "abcdefghijKLMNOPQR!");
    try std.testing.expect(!tc.ft_wrapped(t, 0));
    try expectAscii(t, 1, "next");
}

test "terminal reflow keeps wide glyphs, combining marks and pen attributes together" {
    const t = tc.ft_new(5, 12) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "ab\x1b[1;38;2;31;62;93m界\x1b[0mcde\xcc\x81fg");
    tc.ft_resize(t, 5, 3);
    try expectAscii(t, 0, "ab\x00");
    try std.testing.expect(tc.ft_wrapped(t, 0));
    const wide = try cell(t, 1, 0);
    try std.testing.expectEqual(@as(u32, '界'), wide.chars[0]);
    try std.testing.expectEqual(@as(u8, 2), wide.width);
    try std.testing.expectEqual(@as(u8, 0), (try cell(t, 1, 1)).width);
    try std.testing.expect(wide.attrs & tc.FT_BOLD != 0);
    try std.testing.expectEqual([3]u8{ 31, 62, 93 }, wide.fg);
    try std.testing.expectEqual(@as(u32, 0x301), (try cell(t, 2, 1)).chars[1]);

    tc.ft_resize(t, 5, 12);
    try expectAscii(t, 0, "ab");
    try std.testing.expectEqual(@as(u32, '界'), (try cell(t, 0, 2)).chars[0]);
    for ("cdefg", 4..) |byte, col| {
        try std.testing.expectEqual(@as(u32, byte), (try cell(t, 0, @intCast(col))).chars[0]);
    }
    try std.testing.expect(!tc.ft_wrapped(t, 0));
}

test "terminal reflow preserves delayed autowrap and a cursor after a wide glyph" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "abcd");
    tc.ft_resize(t, 4, 4);
    feed(t, "ef界");
    try expectAscii(t, 0, "abcd");
    try expectAscii(t, 1, "ef");
    try std.testing.expectEqual(@as(u32, '界'), (try cell(t, 1, 2)).chars[0]);

    tc.ft_resize(t, 4, 12);
    feed(t, "!");
    try expectAscii(t, 0, "abcdef");
    try std.testing.expectEqual(@as(u32, '界'), (try cell(t, 0, 6)).chars[0]);
    try std.testing.expectEqual(@as(u32, '!'), (try cell(t, 0, 8)).chars[0]);
}

test "one-row terminal joins autowrapped history but preserves explicit newlines" {
    const t = tc.ft_new(1, 4) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "old\r\nabcdefghij");
    try std.testing.expectEqual(@as(c_int, 3), tc.ft_history(t));
    tc.ft_resize(t, 3, 12);
    try expectAscii(t, 0, "old\x00");
    try expectAscii(t, 1, "abcdefghij");
    try std.testing.expect(!tc.ft_wrapped(t, 0));
}

test "terminal resize reflows the saved shell while an alternate screen is active" {
    const t = tc.ft_new(4, 12) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "abcdefghijklmno\x1b[?1049h\x1b[HALTERNATE");
    tc.ft_resize(t, 4, 6);
    try expectAscii(t, 0, "ALTERN");
    try std.testing.expect(!tc.ft_wrapped(t, 0));
    feed(t, "\x1b[?1049l");
    tc.ft_resize(t, 4, 20);
    feed(t, "!");
    try expectAscii(t, 0, "abcdefghijklmno!");
}

test "terminal resize keeps a scrolled viewport on the same text" {
    const t = tc.ft_new(3, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "first-long-row\r\nanchor-text\r\nthird-line\r\nfourth-line\r\nfifth-line");
    tc.ft_scroll(t, 5);
    try expectAscii(t, 0, "anchor-t");
    tc.ft_resize(t, 3, 6);
    try std.testing.expect(tc.ft_offset(t) > 0);
    try expectAscii(t, 0, "anchor");
    tc.ft_resize(t, 3, 12);
    try expectAscii(t, 0, "anchor-text");
}
