//! Logical typography shared by the notification center, native preview and
//! Classic toast. The presenters apply the output density exactly once.
const std = @import("std");

pub const title_size: f32 = 16;
pub const body_size: f32 = 14;
pub const metadata_size: f32 = 12;
pub const toast_body_lines: usize = 4;

pub const ellipsis = "…";

pub const Band = struct {
    y: f32,
    height: f32,

    pub fn bottom(self: Band) f32 {
        return self.y + self.height;
    }
};

/// The text-only portion of the fixed center card. Controls and action
/// rectangles remain owned by the center. Keep the existing 96px base and
/// the action row at y=93: the two taller lines still fit before it.
pub const Center = struct {
    pub const card_height: f32 = 96;
    pub const metadata = Band{ .y = 6, .height = 20 };
    pub const title = Band{ .y = 26, .height = 24 };
    pub const body_top: f32 = 50;
    pub const body_line_height: f32 = 21;
    pub const body_lines: usize = 2;

    pub fn bodyLine(index: usize) ?Band {
        if (index >= body_lines) return null;
        return .{ .y = body_top + @as(f32, @floatFromInt(index)) * body_line_height, .height = body_line_height };
    }
};

/// A center card cannot allocate a string every time its countdown paints.
/// Append an overflow marker in caller-owned storage. In the pathological
/// case of a very long line, stop on a UTF-8 character boundary.
pub fn markOverflow(line: []const u8, storage: []u8) []const u8 {
    if (storage.len < ellipsis.len) return "";
    var end = @min(line.len, storage.len - ellipsis.len);
    if (end < line.len) while (end > 0 and (line[end] & 0xc0) == 0x80) {
        end -= 1;
    };
    @memcpy(storage[0..end], line[0..end]);
    @memcpy(storage[end..][0..ellipsis.len], ellipsis);
    return storage[0 .. end + ellipsis.len];
}

test "notification typography grows visibly and fits the unchanged card and action slots" {
    const expect = std.testing.expect;
    try expect(title_size > 15 and body_size > 13 and metadata_size > 11);
    try std.testing.expectEqual(@as(f32, 96), Center.card_height);
    try expect(Center.metadata.bottom() <= Center.title.y);
    try expect(Center.title.bottom() <= Center.body_top);
    const first = Center.bodyLine(0).?;
    const last = Center.bodyLine(1).?;
    try expect(first.bottom() <= last.y);
    try expect(last.bottom() <= Center.card_height - 3);
    try expect(Center.bodyLine(2) == null);
    try expect(toast_body_lines == 4);
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        // Adjacent logical edges map to the same rounded device edge;
        // the final body row still ends before the first action hit box.
        var previous_end: f32 = 0;
        for ([_]Band{ Center.metadata, Center.title, first, last }) |band| {
            try expect(@round(band.y * scale) >= previous_end);
            previous_end = @round(band.bottom() * scale);
        }
        try expect(previous_end < @round((Center.card_height - 3) * scale));
    }
}

test "notification overflow marker preserves valid UTF-8 and is bounded" {
    var storage: [64]u8 = undefined;
    try std.testing.expectEqualStrings("long notification…", markOverflow("long notification", &storage));
    try std.testing.expectEqualStrings("更新済み…", markOverflow("更新済み", &storage));
    var short: [8]u8 = undefined;
    const fitted = markOverflow("更新済み", &short);
    try std.testing.expectEqualStrings("更…", fitted);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fitted));
    try std.testing.expectEqualStrings("…", markOverflow("", short[0..3]));
}
