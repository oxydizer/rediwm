//! Render only fixed mask glyphs; never pass actual input bytes to the renderer.
const std = @import("std");

const glyph = "•";
const bullets = "••••••••••••••••••••••••";
const max_visible = bullets.len / glyph.len;

pub fn text(count: usize) []const u8 {
    // Keep the multiplication in usize. A narrow inferred integer can
    // overflow when the visible count reaches eleven UTF-8 glyphs.
    const visible: usize = @min(count, max_visible);
    return bullets[0 .. visible * glyph.len];
}

test "mask length stays bounded and UTF-8 aligned for every visible count" {
    for (0..(max_visible + 2)) |count| {
        const expected: usize = @min(count, max_visible);
        const masked = text(count);
        try std.testing.expectEqual(expected * glyph.len, masked.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(masked));
        for (0..expected) |i| {
            try std.testing.expectEqualStrings(glyph, masked[i * glyph.len ..][0..glyph.len]);
        }
    }
    try std.testing.expectEqualStrings(bullets, text(std.math.maxInt(usize)));
}
