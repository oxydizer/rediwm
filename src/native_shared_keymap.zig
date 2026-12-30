//! A keymap that clients may read. The compositor has already changed into its
//! private runtime. Only a read-only descriptor is shared with clients, even
//! for old seat versions.
const std = @import("std");
const c = @import("native_scene");

pub fn share(text: []const u8) ?c_int {
    var path = ".native-keymap-XXXXXX".*;
    const writer = c.mkstemp(&path);
    if (writer < 0) return null;
    defer _ = c.close(writer);
    const reader = c.open(&path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    const unlinked = c.unlink(&path) == 0;
    if (unlinked and reader >= 0 and text.len <= std.math.maxInt(u32) and
        c.write(writer, text.ptr, text.len) == @as(isize, @intCast(text.len))) return reader;
    if (reader >= 0) _ = c.close(reader);
    return null;
}
