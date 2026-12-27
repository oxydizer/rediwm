// Match Classic's patched wlroots title contract. Preserve every well-formed
// scalar; replace each malformed byte with '?', never expand a Wayland title.
const std = @import("std");

pub fn repair(bytes: []u8) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const width = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (width != 0 and width <= bytes.len - i and std.unicode.utf8ValidateSlice(bytes[i..][0..width])) {
            i += width;
        } else {
            bytes[i] = '?';
            i += 1;
        }
    }
}

test "retains valid UTF-8 and repairs every invalid byte without expanding" {
    const t = std.testing;
    const cases: []const struct { input: []const u8, expected: []const u8 } = &.{
        .{ .input = "", .expected = "" },
        .{ .input = "Valid café 日本語 🙂", .expected = "Valid café 日本語 🙂" },
        .{ .input = "\u{80}\u{7ff}\u{800}\u{d7ff}\u{e000}\u{ffff}\u{10000}\u{10ffff}", .expected = "\u{80}\u{7ff}\u{800}\u{d7ff}\u{e000}\u{ffff}\u{10000}\u{10ffff}" },
        .{ .input = "lone \x80 byte", .expected = "lone ? byte" },
        .{ .input = "overlong \xc0\xaf", .expected = "overlong ??" },
        .{ .input = "surrogate \xed\xa0\x80", .expected = "surrogate ???" },
        .{ .input = "too high \xf4\x90\x80\x80", .expected = "too high ????" },
        .{ .input = "truncated \xe2\x82", .expected = "truncated ??" },
        .{ .input = "mixed \xff café 🙂", .expected = "mixed ? café 🙂" },
    };
    for (cases) |case| {
        const bytes = try t.allocator.dupe(u8, case.input);
        defer t.allocator.free(bytes);
        repair(bytes);
        try t.expectEqualStrings(case.expected, bytes);
        try t.expectEqual(case.input.len, bytes.len);
        try t.expect(std.unicode.utf8ValidateSlice(bytes));
    }
    var long: [3500]u8 = @splat(0xff);
    repair(&long);
    for (long) |byte| try t.expectEqual(@as(u8, '?'), byte);
}
