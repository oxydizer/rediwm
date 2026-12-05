//! Character ranges shared by selection hit testing, painting and copying.
const std = @import("std");
const layout = @import("layout.zig");

pub const Range = struct {
    start: usize,
    end: usize,

    pub fn text(self: Range, utf8: []const u8) []const u8 {
        var iterator = (std.unicode.Utf8View.init(utf8) catch return "").iterator();
        var index: usize = 0;
        while (index < self.start) : (index += 1) _ = iterator.nextCodepointSlice() orelse return "";
        const first = iterator.i;
        while (index < self.end) : (index += 1) _ = iterator.nextCodepointSlice() orelse break;
        return utf8[first..iterator.i];
    }
};

/// Nearest insertion position. Zero-area rectangles (line breaks) are not
/// pointer targets, but remain in the copied range between visible glyphs.
pub fn position(rects: []const layout.Rect, point: layout.Point) ?usize {
    var best: ?usize = null;
    var distance = std.math.inf(f64);
    for (rects, 0..) |rect, i| {
        if (rect.w <= 0 or rect.h <= 0) continue;
        const dx = point.x - std.math.clamp(point.x, rect.x, rect.x + rect.w);
        const dy = point.y - std.math.clamp(point.y, rect.y, rect.y + rect.h);
        const distance_squared = dx * dx + dy * dy;
        if (distance_squared < distance) {
            distance = distance_squared;
            best = i + @as(usize, if (point.x >= rect.x + rect.w / 2) 1 else 0);
        }
    }
    return best;
}

pub fn between(rects: []const layout.Rect, from: layout.Point, to: layout.Point) ?Range {
    const start = position(rects, from) orelse return null;
    const end = position(rects, to) orelse return null;
    if (start == end) return null;
    return .{ .start = @min(start, end), .end = @max(start, end) };
}
