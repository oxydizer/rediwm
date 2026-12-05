//! Shared horizontal coordinate calculation for the editor's document caret.

/// Places the caret using the same text origin as the line painter. caret_x
/// is Pango's 1/1024-pixel coordinate; the origin and scroll are logical pixels.
pub fn screenX(caret_x: i32, text_origin_x: f64, scroll_x: f64) f32 {
    return @floatCast(@as(f64, @floatFromInt(caret_x)) / 1024 + text_origin_x - scroll_x);
}

test "document caret shares the text origin with and without line numbers" {
    const caret_x: i32 = 12 * 1024;
    for ([_]f64{ 16, 64 }) |origin| {
        try @import("std").testing.expectEqual(
            @as(f32, @floatCast(origin + 12)),
            screenX(caret_x, origin, 0),
        );
        try @import("std").testing.expectEqual(
            @as(f32, @floatCast(origin + 7)),
            screenX(caret_x, origin, 5),
        );
    }
}
