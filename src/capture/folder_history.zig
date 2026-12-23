//! Session-local folder receipts for successful capture publication.
const std = @import("std");
pub const Kind = enum { screenshots, recordings };
const max_path = 4096;

pub const History = struct {
    slots: [2]Slot = @splat(.{}),
    const Slot = struct { bytes: [max_path]u8 = undefined, len: usize = 0 };

    pub fn folder(self: *const History, kind: Kind) ?[]const u8 {
        const slot = &self.slots[@backingInt(kind)];
        return if (slot.len == 0) null else slot.bytes[0..slot.len];
    }

    pub fn present(self: *const History) bool {
        return self.folder(.screenshots) != null or self.folder(.recordings) != null;
    }

    /// Accept the final published filename, not a candidate destination.
    /// Return true if the stored parent changed. No allocation or disk I/O.
    pub fn remember(self: *History, kind: Kind, path: []const u8) bool {
        if (path.len == 0 or path.len > max_path or !std.fs.path.isAbsolute(path) or
            std.mem.indexOfScalar(u8, path, 0) != null) return false;
        const parent = std.fs.path.dirname(path) orelse return false;
        if (parent.len == 0 or parent.len > max_path) return false;
        const slot = &self.slots[@backingInt(kind)];
        if (std.mem.eql(u8, slot.bytes[0..slot.len], parent)) return false;
        @memcpy(slot.bytes[0..parent.len], parent);
        slot.len = parent.len;
        return true;
    }
};

test "capture folders remember actual parents independently" {
    var history: History = .{};
    try std.testing.expect(!history.present());
    try std.testing.expect(!history.remember(.screenshots, "relative.png"));
    try std.testing.expect(!history.remember(.recordings, "/bad\x00/file.mp4"));
    try std.testing.expect(!history.present());
    var path = "/home/u/Pictures/Snap pics/Screenshot-001.png".*;
    try std.testing.expect(history.remember(.screenshots, &path));
    @memset(&path, 'x');
    try std.testing.expect(history.present());
    try std.testing.expectEqualStrings("/home/u/Pictures/Snap pics", history.folder(.screenshots).?);
    try std.testing.expect(history.folder(.recordings) == null);
    try std.testing.expect(!history.remember(.screenshots, "/home/u/Pictures/Snap pics/Screenshot-002.png"));
    try std.testing.expect(history.remember(.recordings, "/home/u/Videos/Recordings/Video-001.mp4"));
    try std.testing.expectEqualStrings("/home/u/Videos/Recordings", history.folder(.recordings).?);
    try std.testing.expect(history.remember(.screenshots, "/mnt/other folder/new.png"));
    try std.testing.expectEqualStrings("/mnt/other folder", history.folder(.screenshots).?);
    try std.testing.expectEqualStrings("/home/u/Videos/Recordings", history.folder(.recordings).?);
}
