//! Windows icons and cursors: the largest picture in the file.
const std = @import("std");
const bmp = @import("bmp.zig");
const metadata = @import("metadata.zig");
const Whole = @import("photo.zig").Whole;

pub const Picture = union(enum) {
    /// Modern icons hold whole PNG files.
    png: []const u8,
    bitmap: []const u8,
};

pub fn largest(bytes: []const u8) !Picture {
    if (bytes.len < 6) return error.InvalidImage;
    const count = std.mem.readInt(u16, bytes[4..6], .little);
    if (count == 0 or (bytes.len - 6) / 16 < count) return error.InvalidImage;
    var best: ?[]const u8 = null;
    var best_score: usize = 0;
    for (0..count) |index| {
        const entry = bytes[6 + index * 16 ..][0..16];
        // Zero stands for 256.
        const w = if (entry[0] == 0) 256 else @as(usize, entry[0]);
        const h = if (entry[1] == 0) 256 else @as(usize, entry[1]);
        const depth = @min(32, std.mem.readInt(u16, entry[6..8], .little)); // A cursor's hot spot here only breaks ties.
        const len: usize = std.mem.readInt(u32, entry[8..12], .little);
        const start: usize = std.mem.readInt(u32, entry[12..16], .little);
        if (start > bytes.len or len > bytes.len - start or len < 12) continue;
        const score = w * h * 64 + depth;
        if (best == null or score > best_score) {
            best = bytes[start..][0..len];
            best_score = score;
        }
    }
    const picture = best orelse return error.InvalidImage;
    return if (metadata.isPng(picture)) .{ .png = picture } else .{ .bitmap = picture };
}
