//! Owned, bounded MPRIS metadata. No message-backed slices survive decoding.
const std = @import("std");

pub fn Text(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// Exact values only: never truncate a URI or track identifier.
        /// Clear the previous value on rejection.
        pub fn set(self: *Self, value: []const u8) bool {
            if (value.len > capacity or !std.unicode.utf8ValidateSlice(value) or
                std.mem.indexOfScalar(u8, value, 0) != null)
            {
                self.* = .{};
                return false;
            }
            var next: Self = .{};
            @memcpy(next.bytes[0..value.len], value);
            next.len = value.len;
            self.* = next;
            return true;
        }
    };
}

pub const Metadata = struct {
    title: Text(512) = .{},
    album: Text(512) = .{},
    artist: Text(512) = .{},
    artwork_uri: Text(2048) = .{},
    track_id: Text(1024) = .{},
    duration_us: ?i64 = null,
};

pub const Snapshot = struct {
    metadata: Metadata = .{},
    position_us: ?i64 = null,
    rate: ?f64 = null,
    can_seek: bool = false,
};

test "bounded text owns its bytes and clears rejected values" {
    var source = [_]u8{ 'a', 'b', 'c' };
    var value: Text(3) = .{};
    try std.testing.expect(value.set(&source));
    source[0] = 'z';
    const copy = value;
    try std.testing.expectEqualStrings("abc", copy.slice());
    try std.testing.expect(!value.set("abcd"));
    try std.testing.expectEqualStrings("", value.slice());
    try std.testing.expectEqualStrings("abc", copy.slice());
}

test "bounded text rejects invalid UTF-8 and embedded NUL" {
    var value: Text(4) = .{};
    try std.testing.expect(value.set("éé"));
    try std.testing.expectEqualStrings("éé", value.slice());
    try std.testing.expect(!value.set("ééa"));
    try std.testing.expect(!value.set(&.{0xc3}));
    try std.testing.expect(!value.set("a\x00b"));
    try std.testing.expectEqualStrings("", value.slice());
}

test "shorter replacement has canonical storage for equality" {
    var a: Text(8) = .{};
    var b: Text(8) = .{};
    try std.testing.expect(a.set("previous"));
    try std.testing.expect(a.set("new"));
    try std.testing.expect(b.set("new"));
    try std.testing.expect(std.meta.eql(a, b));
}

test "snapshot defaults fail closed and storage stays bounded" {
    const snapshot: Snapshot = .{};
    try std.testing.expect(!snapshot.can_seek);
    try std.testing.expect(snapshot.position_us == null);
    try std.testing.expect(snapshot.metadata.duration_us == null);
    try std.testing.expect(@sizeOf(Snapshot) <= 5 * 1024);
}
