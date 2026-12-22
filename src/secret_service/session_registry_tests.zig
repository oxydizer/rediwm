const std = @import("std");
const registry = @import("session_registry.zig");
const T = registry.Registry(@import("../dbus/wire.zig"));
const synthetic_key: [registry.key_size]u8 = @splat(0x42);

test "session identity is connection-owned and closed IDs are never reused" {
    var sessions: T = .{};
    defer sessions.clear();
    try std.testing.expectError(error.InvalidOwner, sessions.insert("application.name", &synthetic_key));
    const a = try sessions.insert(":1.3", &synthetic_key);
    const b = try sessions.insert(":1.4", &synthetic_key);
    try std.testing.expectEqualSlices(u8, &synthetic_key, try sessions.lookup(":1.3", a));
    try std.testing.expectError(error.NoSession, sessions.lookup(":1.4", a));
    try std.testing.expectError(error.NoSession, sessions.close(":1.4", a));
    try sessions.close(":1.3", a);
    try std.testing.expectError(error.NoSession, sessions.lookup(":1.3", a));
    const c = try sessions.insert(":1.3", &synthetic_key);
    try std.testing.expect(c > b);
    sessions.retire(":1.3");
    try std.testing.expectError(error.NoSession, sessions.lookup(":1.3", c));
    _ = try sessions.lookup(":1.4", b);
    sessions.clear();
    try std.testing.expectError(error.NoSession, sessions.lookup(":1.4", b));
    try std.testing.expect((try sessions.insert(":1.4", &synthetic_key)) > c);
}

test "per-connection and total session quotas do not evict existing sessions" {
    var sessions: T = .{};
    defer sessions.clear();
    for (0..registry.max_sessions / registry.max_per_owner) |i| {
        var owner_buf: [32]u8 = undefined;
        const owner = try std.fmt.bufPrint(&owner_buf, ":1.{d}", .{i});
        for (0..registry.max_per_owner) |_| _ = try sessions.insert(owner, &synthetic_key);
        try std.testing.expectError(error.LimitExceeded, sessions.insert(owner, &synthetic_key));
    }
    try std.testing.expectError(error.LimitExceeded, sessions.insert(":1.99", &synthetic_key));
    _ = try sessions.lookup(":1.0", 1);
    sessions.retire(":1.0");
    _ = try sessions.insert(":1.99", &synthetic_key);
}
