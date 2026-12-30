//! Read-only metadata about the inherited SSH agent socket. This does not
//! connect to the agent, enumerate identities, sign, add, remove or start it.
const std = @import("std");
const platform = @import("platform");

pub const Status = enum { not_configured, socket_found, unverified };

fn classify(path: ?[]const u8, metadata: ?platform.fs.Stat, uid: u32) Status {
    const name = path orelse return .not_configured;
    if (name.len == 0) return .not_configured;
    if (name.len > 4096 or !std.fs.path.isAbsolute(name)) return .unverified;
    const stat = metadata orelse return .unverified;
    if (stat.uid != uid or stat.mode & std.posix.S.IFMT != std.posix.S.IFSOCK) return .unverified;
    return .socket_found;
}

pub fn inspect(path: ?[:0]const u8, uid: u32) Status {
    const name = path orelse return .not_configured;
    if (name.len == 0) return .not_configured;
    if (name.len > 4096 or !std.fs.path.isAbsolute(name)) return .unverified;
    // Existing agent paths can legitimately be symlinks. Observe the
    // resolved socket metadata only, without reading or opening it.
    return classify(name, platform.fs.stat(name.ptr), uid);
}

test "only metadata for an existing same-user socket counts as configured" {
    const owner: u32 = 1000;
    const path = "/scratch/synthetic-agent.sock";
    const socket: platform.fs.Stat = .{ .dev = 1, .ino = 2, .uid = owner, .gid = owner, .mode = std.posix.S.IFSOCK | 0o600, .changed = .{ 0, 0 } };
    try std.testing.expectEqual(Status.not_configured, classify(null, null, owner));
    try std.testing.expectEqual(Status.not_configured, classify("", null, owner));
    try std.testing.expectEqual(Status.unverified, classify("relative", socket, owner));
    try std.testing.expectEqual(Status.unverified, classify(path, null, owner));
    try std.testing.expectEqual(Status.socket_found, classify(path, socket, owner));
    try std.testing.expectEqual(Status.unverified, classify(path, socket, owner + 1));
    var regular = socket;
    regular.mode = std.posix.S.IFREG | 0o600;
    try std.testing.expectEqual(Status.unverified, classify(path, regular, owner));
}
