//! Player session address selection. Never autolaunch a bus.
const std = @import("std");

/// Explicit session addresses never autolaunch a D-Bus daemon. The fallback
/// preserves Files' existing XDG runtime bus check.
pub fn resolve(a: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    if (environ.getPosix("DBUS_SESSION_BUS_ADDRESS")) |address| return a.dupe(u8, address);
    const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoSessionBus;
    var address: std.ArrayList(u8) = .empty;
    errdefer address.deinit(a);
    try address.appendSlice(a, "unix:path=");
    const hex = "0123456789ABCDEF";
    for (runtime) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/._-", byte) != null) {
            try address.append(a, byte);
        } else {
            try address.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
    try address.appendSlice(a, "/bus");
    return address.toOwnedSlice(a);
}

test "explicit session address wins over the runtime directory" {
    const t = std.testing;
    const entries = [_:null]?[*:0]const u8{
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/private",
        "XDG_RUNTIME_DIR=/tmp/runtime directory",
    };
    const environ: std.process.Environ = .{ .block = .{ .slice = &entries } };
    const address = try resolve(t.allocator, environ);
    defer t.allocator.free(address);
    try t.expectEqualStrings("unix:path=/tmp/private", address);
}
