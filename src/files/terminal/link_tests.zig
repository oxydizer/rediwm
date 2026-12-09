const std = @import("std");
const tc = @import("model.zig").c;
const links = @import("links.zig");

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

test "terminal finds printed URLs across soft wraps and excludes surrounding punctuation" {
    const t = tc.ft_new(4, 12) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "(https://example.test/path).\r\nnext");
    const top = tc.ft_line(t);
    var buffer: [links.buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings("https://example.test/path", links.at(t, .{ .line = top + 1, .col = 1 }, &buffer).?);
    try std.testing.expect(links.at(t, .{ .line = top, .col = 0 }, &buffer) == null);
    try std.testing.expect(links.at(t, .{ .line = top + 2, .col = 2 }, &buffer) == null);
}

test "OSC 8 destinations survive scrollback and resize and can use a printed label" {
    const t = tc.ft_new(2, 12) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    for ("\x1b]8;id=first;https://example.test/\x1b\\界link\x1b]8;;\x07 plain\r\nnext\r\nend") |byte| feed(t, &.{byte});
    var buffer: [links.buffer_size]u8 = undefined;
    const first = tc.ft_line(t) - tc.ft_history(t);
    try std.testing.expectEqualStrings("https://example.test/", links.at(t, .{ .line = first, .col = 1 }, &buffer).?);
    try std.testing.expect(tc.ft_link_at(t, first, 7) == null);

    tc.ft_resize(t, 3, 5);
    const oldest = tc.ft_line(t) - tc.ft_history(t);
    try std.testing.expectEqualStrings("https://example.test/", links.at(t, .{ .line = oldest + 1, .col = 0 }, &buffer).?);
    feed(t, "\r\n\x1b]8;;file:///tmp/untrusted\x07file\x1b]8;;\x07");
    try std.testing.expect(links.at(t, .{ .line = tc.ft_line(t) + 2, .col = 1 }, &buffer) == null);
}
