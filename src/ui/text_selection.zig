//! Allocation-free text selection policy shared by native editors.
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

    /// Call during an armed drag, not on ordinary button release.
    /// Once the pointer leaves the press slop, the next click starts fresh.
    pub fn dragMotion(self: *ClickRun, x: f64, y: f64, slop: f64) bool {
        const last = self.last orelse return false;
        if (@abs(x - last.x) <= slop and @abs(y - last.y) <= slop) return false;
        self.reset();
        return true;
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

pub const Mode = enum { standard, filename, whole_name };
pub const Range = struct { start: usize, end: usize };
pub const multi_click_ms: i64 = 400;
pub const multi_click_slop: f64 = 4;

pub fn boundary(value: []const u8, pos: usize) usize {
    var i = @min(pos, value.len);
    while (i > 0 and i < value.len and (value[i] & 0xc0) == 0x80) : (i -= 1) {}
    return i;
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

/// Preserve the generic widget's existing non-word fallback.
pub fn wordRange(value: []const u8, pos: usize) Range {
    if (value.len == 0) return .{ .start = 0, .end = 0 };
    const probe = boundary(value, @min(pos, value.len - 1));
    if (!wordByte(value[probe])) return .{ .start = 0, .end = value.len };
    var start = probe;
    while (start > 0 and wordByte(value[start - 1])) : (start -= 1) {}
    var end = probe;
    while (end < value.len and wordByte(value[end])) : (end += 1) {}
    return .{ .start = start, .end = end };
}

pub fn doubleRange(value: []const u8, hit: usize, mode: Mode) Range {
    if (mode == .standard) return wordRange(value, hit);
    const range = rangeAt(value, boundary(value, hit), mode == .whole_name);
    return .{ .start = range[0], .end = range[1] };
}

pub const Decision = union(enum) {
    caret: struct { offset: usize, extend: bool },
    select_range: Range,

    pub fn startsDrag(self: Decision) bool {
        return self == .caret;
    }
};

/// The adapter supplies distinct insertion and character hit offsets.
/// Shift always extends from the editor's existing anchor.
pub fn decide(value: []const u8, mode: Mode, count: u8, caret: usize, hit: usize, shift: bool) Decision {
    if (shift or count <= 1) return .{ .caret = .{ .offset = boundary(value, caret), .extend = shift } };
    return .{ .select_range = if (count == 2) doubleRange(value, hit, mode) else .{ .start = 0, .end = value.len } };
}

test "standard mode preserves word and non-word fallback" {
    const value = "one café_two!";
    const range = doubleRange(value, 7, .standard);
    try std.testing.expectEqualStrings("café_two", value[range.start..range.end]);
    try std.testing.expectEqual(Range{ .start = 0, .end = value.len }, doubleRange(value, 3, .standard));
    try std.testing.expectEqual(Range{ .start = 0, .end = 0 }, doubleRange("", 99, .standard));
}

test "press decisions separate insertion and character hits" {
    const value = "abc.txt";
    const single = decide(value, .filename, 1, 3, 2, false);
    try std.testing.expect(single.startsDrag());
    try std.testing.expectEqual(@as(usize, 3), single.caret.offset);
    const double = decide(value, .filename, 2, 3, 2, false);
    try std.testing.expect(!double.startsDrag());
    try std.testing.expectEqual(Range{ .start = 0, .end = 3 }, double.select_range);
    try std.testing.expectEqual(Range{ .start = 0, .end = 7 }, decide(value, .filename, 3, 3, 2, false).select_range);
    const shifted = decide("é", .standard, 3, 1, 0, true);
    try std.testing.expect(shifted.caret.extend);
    try std.testing.expectEqual(@as(usize, 0), shifted.caret.offset);
}

test "click threshold boundaries and clock reversal" {
    var run: ClickRun = .{};
    try std.testing.expectEqual(@as(u8, 1), run.press(0, 0, 0, false, multi_click_ms, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 2), run.press(400, 4, -4, false, multi_click_ms, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 1), run.press(801, 4, -4, false, multi_click_ms, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 1), run.press(800, 4, -4, false, multi_click_ms, multi_click_slop));
}

test "drag interruption and independent fields" {
    var a: ClickRun = .{};
    var b: ClickRun = .{};
    _ = a.press(0, 0, 0, false, multi_click_ms, multi_click_slop);
    try std.testing.expect(!a.dragMotion(4, 4, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 1), b.press(50, 0, 0, false, multi_click_ms, multi_click_slop));
    try std.testing.expect(a.dragMotion(4.1, 0, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 1), a.press(100, 0, 0, false, multi_click_ms, multi_click_slop));
    try std.testing.expectEqual(@as(u8, 2), b.press(100, 0, 0, false, multi_click_ms, multi_click_slop));
    b.reset();
    try std.testing.expectEqual(@as(u8, 1), b.press(150, 0, 0, false, multi_click_ms, multi_click_slop));
}

test "all modes return bounded UTF-8 ranges" {
    const names = [_][]const u8{ "", "雪.été", "a.🦊", ".config.json", "archive.TAR.GZ", "a b", "name." };
    for (names) |name| {
        for (0..name.len + 2) |hit| {
            for ([_]Mode{ .standard, .filename, .whole_name }) |mode| {
                const range = doubleRange(name, hit, mode);
                try std.testing.expect(range.start <= range.end and range.end <= name.len);
                try std.testing.expectEqual(range.start, boundary(name, range.start));
                try std.testing.expectEqual(range.end, boundary(name, range.end));
            }
        }
    }
}
