/// A session-local receipt for the most recently published interactive capture.
const std = @import("std");
pub const Kind = enum { screenshots, recordings };
const max_path = 4096;

pub const History = struct {
    bytes: [max_path]u8 = undefined,
    len: usize = 0,
    kind: Kind = .screenshots,

    pub fn path(self: *const History) ?[]const u8 {
        return if (self.len == 0) null else self.bytes[0..self.len];
    }

    pub fn present(self: *const History) bool {
        return self.len != 0;
    }

    /// Accept only a final published filename. Own the bytes independently of
    /// the worker's receipt. A new screenshot in the same directory replaces it.
    pub fn remember(self: *History, kind: Kind, published_path: []const u8) bool {
        if (published_path.len == 0 or published_path.len > max_path or
            !std.fs.path.isAbsolute(published_path) or
            std.mem.indexOfScalar(u8, published_path, 0) != null) return false;
        const parent = std.fs.path.dirname(published_path) orelse return false;
        if (parent.len == 0 or std.fs.path.basename(published_path).len == 0) return false;
        if (self.kind == kind and std.mem.eql(u8, self.bytes[0..self.len], published_path)) return false;
        @memcpy(self.bytes[0..published_path.len], published_path);
        self.len = published_path.len;
        self.kind = kind;
        return true;
    }

    /// Dismiss the receipt, without changing the file itself.
    pub fn dismiss(self: *History) bool {
        if (!self.present()) return false;
        self.len = 0;
        return true;
    }
};

test "only the latest actual publication survives until dismissal" {
    var history: History = .{};
    try std.testing.expect(!history.present());
    try std.testing.expect(!history.dismiss());
    try std.testing.expect(!history.remember(.screenshots, "relative.png"));
    try std.testing.expect(!history.remember(.recordings, "/bad\x00/file.mp4"));
    var file = "/home/u/Pictures/Snap pics/Screenshot-001.png".*;
    try std.testing.expect(history.remember(.screenshots, &file));
    @memset(&file, 'x');
    try std.testing.expectEqualStrings("/home/u/Pictures/Snap pics/Screenshot-001.png", history.path().?);
    try std.testing.expect(history.remember(.screenshots, "/home/u/Pictures/Snap pics/Screenshot-002.png"));
    try std.testing.expect(!history.remember(.screenshots, "/home/u/Pictures/Snap pics/Screenshot-002.png"));
    try std.testing.expectEqualStrings("/home/u/Pictures/Snap pics/Screenshot-002.png", history.path().?);
    try std.testing.expect(history.remember(.recordings, "/home/u/Videos/Recordings/Video-001.mp4"));
    try std.testing.expectEqual(.recordings, history.kind);
    try std.testing.expectEqualStrings("/home/u/Videos/Recordings/Video-001.mp4", history.path().?);
    try std.testing.expect(history.dismiss());
    try std.testing.expect(history.path() == null);
    try std.testing.expect(!history.dismiss());
    try std.testing.expect(history.remember(.screenshots, "/home/u/Pictures/Snap pics/Screenshot-003.png"));
}
