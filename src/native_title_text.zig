//! XDG titles are presentation text. Match Classic's
//! patches/wlroots/0001-repair-window-titles.patch at the protocol boundary.
//! Keep the byte length unchanged so forwarding cannot expand Wayland messages.
const std = @import("std");

pub fn repair(bytes: []u8) void {
    if (std.unicode.utf8ValidateSlice(bytes)) return;
    var i: usize = 0;
    while (i < bytes.len) {
        const first = bytes[i];
        const width: usize = if (first < 0x80) 1 else if (first >= 0xc2 and first <= 0xdf) 2 else if (first >= 0xe0 and first <= 0xef) 3 else if (first >= 0xf0 and first <= 0xf4) 4 else 0;
        if (width != 0 and width <= bytes.len - i and std.unicode.utf8ValidateSlice(bytes[i..][0..width])) {
            i += width;
        } else {
            bytes[i] = '?';
            i += 1;
        }
    }
}

test "native read IPC title repair matches Classic byte-preserving fixtures" {
    const t = std.testing;
    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "Initial \xff title", .expected = "Initial ? title" },
        .{ .raw = "Valid café 日本語 🙂", .expected = "Valid café 日本語 🙂" },
        .{ .raw = "\x80", .expected = "?" },
        .{ .raw = "\xc0\xaf", .expected = "??" },
        .{ .raw = "\xed\xa0\x80", .expected = "???" },
        .{ .raw = "\xf4\x90\x80\x80", .expected = "????" },
        .{ .raw = "\xe2\x82", .expected = "??" },
        .{ .raw = "\xff café 🙂", .expected = "? café 🙂" },
        .{ .raw = "", .expected = "" },
    };
    for (cases) |item| {
        const copy = try t.allocator.dupe(u8, item.raw);
        defer t.allocator.free(copy);
        repair(copy);
        try t.expectEqualStrings(item.expected, copy);
        try t.expect(std.unicode.utf8ValidateSlice(copy));
    }
    var long: [3500]u8 = @splat(0xff);
    repair(&long);
    for (long) |byte| try t.expectEqual(@as(u8, '?'), byte);
}
