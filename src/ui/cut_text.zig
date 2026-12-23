//! Debug builds only: records each text that was shortened with "…" to fit its
//! box, for `scripts/i18n-cutoffs.py`. `REDIWM_CUT_TEXT_LOG` names the file;
//! without it, and in every other build, nothing is recorded. The file holds
//! whatever was cut, file names included, so it is opt-in and never a log line.
//! Not thread-safe about `origin`, like the painters that set it.

const std = @import("std");
const active = @import("builtin").mode == .debug;

/// Where the current raster layer sits on its surface, in device pixels.
pub var origin: [2]f64 = .{ 0, 0 };

pub const Box = struct { x: f64, y: f64, w: f64, h: f64 };

/// `box` is in device pixels of the buffer being painted.
pub fn note(text: []const u8, box: Box) void {
    if (!active) return;
    const path = std.c.getenv("REDIWM_CUT_TEXT_LOG") orelse return;
    var buffer: [8192]u8 = undefined;
    const bytes = line(&buffer, text, .{ .x = box.x + origin[0], .y = box.y + origin[1], .w = box.w, .h = box.h }) orelse return;
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    // One write per line, so lines from several threads stay whole.
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

fn line(buffer: []u8, text: []const u8, box: Box) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    std.json.Stringify.value(.{ .text = text, .x = @round(box.x), .y = @round(box.y), .w = @round(box.w), .h = @round(box.h) }, .{}, &writer) catch return null;
    writer.writeByte('\n') catch return null;
    return writer.buffered();
}

test "a cut text is one JSON line" {
    var buffer: [256]u8 = undefined;
    const bytes = line(&buffer, "Größe \"x\"\nneu", .{ .x = 1.4, .y = 2, .w = 30.6, .h = 14 }).?;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\n"));
    const parsed = try std.json.parseFromSlice(struct { text: []const u8, x: f64, y: f64, w: f64, h: f64 }, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Größe \"x\"\nneu", parsed.value.text);
    try std.testing.expectEqual(@as(f64, 31), parsed.value.w);
    try std.testing.expect(line(buffer[0..8], "too long", .{ .x = 0, .y = 0, .w = 0, .h = 0 }) == null);
}
