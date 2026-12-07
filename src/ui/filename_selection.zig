//! Allocation-free filename selection policy shared by native editors.
const std = @import("std");

pub const compound_suffixes = [_][]const u8{ ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst" };

/// Offset of the leading extension separator, or name.len for no extension.
pub fn stemLength(name: []const u8) usize {
    for (compound_suffixes) |suffix| {
        if (name.len > suffix.len and std.ascii.endsWithIgnoreCase(name, suffix))
            return name.len - suffix.len;
    }
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name.len;
    return if (dot == 0 or dot + 1 == name.len) name.len else dot;
}

/// character is a byte offset of the hit character, not a rounded caret.
/// An offset at or beyond the end selects the final component.
pub fn rangeAt(name: []const u8, character: usize, whole_name: bool) [2]usize {
    const stem = if (whole_name) name.len else stemLength(name);
    if (stem == name.len) return .{ 0, name.len };
    const at = @min(character, name.len - 1);
    if (at < stem) return .{ 0, stem };
    if (at == stem) return .{ stem, stem + 1 };
    return .{ stem + 1, name.len };
}

/// One instance per active field; reset on lifecycle, edits and drag.
pub const ClickRun = struct {
    last: ?Press = null,
    const Press = struct { time: i64, x: f64, y: f64, count: u8 };

    pub fn reset(self: *ClickRun) void {
        self.last = null;
    }

    pub fn press(self: *ClickRun, now: i64, x: f64, y: f64, shift: bool, max_ms: i64, slop: f64) u8 {
        if (shift) {
            self.reset();
            return 1;
        }
        var count: u8 = 1;
        if (self.last) |last| {
            if (now >= last.time and now -| last.time <= max_ms and
                @abs(x - last.x) <= slop and @abs(y - last.y) <= slop)
                count = last.count % 3 + 1;
        }
        self.last = .{ .time = now, .x = x, .y = y, .count = count };
        return count;
    }
};

test "filename component selection" {
    const cases = [_]struct { name: []const u8, at: usize, expected: []const u8 }{
        .{ .name = "filename.txt", .at = 3, .expected = "filename" },
        .{ .name = "filename.txt", .at = 8, .expected = "." },
        .{ .name = "filename.txt", .at = 9, .expected = "txt" },
        .{ .name = "filename.txt", .at = 99, .expected = "txt" },
        .{ .name = "my holiday photo.jpg", .at = 3, .expected = "my holiday photo" },
        .{ .name = "report.final.pdf", .at = 6, .expected = "report.final" },
        .{ .name = "archive.tar.gz", .at = 11, .expected = "tar.gz" },
        .{ .name = "archive.TAR.BZ2", .at = 1, .expected = "archive" },
        .{ .name = "archive.tar.xz", .at = 9, .expected = "tar.xz" },
        .{ .name = "archive.tar.zst", .at = 12, .expected = "tar.zst" },
        .{ .name = "archive.tar.pdf", .at = 1, .expected = "archive.tar" },
        .{ .name = ".bashrc", .at = 0, .expected = ".bashrc" },
        .{ .name = ".config.json", .at = 1, .expected = ".config" },
        .{ .name = "README", .at = 1, .expected = "README" },
        .{ .name = "name.", .at = 4, .expected = "name." },
        .{ .name = "", .at = 0, .expected = "" },
        .{ .name = "雪.été", .at = 5, .expected = "été" },
    };
    for (cases) |case| {
        const range = rangeAt(case.name, case.at, false);
        try std.testing.expectEqualStrings(case.expected, case.name[range[0]..range[1]]);
    }
    try std.testing.expectEqual([2]usize{ 0, 10 }, rangeAt("Folder.txt", 8, true));
}

test "click sequence cycles and resets" {
    var run: ClickRun = .{};
    try std.testing.expectEqual(@as(u8, 1), run.press(0, 10, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 2), run.press(100, 10, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 3), run.press(200, 10, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 1), run.press(300, 10, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 1), run.press(400, 20, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 1), run.press(900, 20, 10, false, 400, 4));
    try std.testing.expectEqual(@as(u8, 1), run.press(950, 20, 10, true, 400, 4));
    try std.testing.expectEqual(@as(u8, 1), run.press(960, 20, 10, false, 400, 4));
    run.reset();
    try std.testing.expectEqual(@as(u8, 1), run.press(970, 20, 10, false, 400, 4));
}
