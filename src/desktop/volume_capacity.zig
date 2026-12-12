//! Read-only capacity probe for a Desktop volume Properties request.
//! This runs on the filesystem worker, never on the Wayland thread.
//! A volume is not a file: never infer its identity solely from its pathname.
const std = @import("std");
const builtin = @import("builtin");
const mounts = @import("platform").mounts;
const c = @import("c_gfx");

pub const Capacity = struct {
    total: u64,
    free: u64,
    available: u64,

    pub fn used(self: Capacity) u64 {
        return self.total -| self.free;
    }
};

pub const Error = error{
    UnsupportedPlatform,
    InvalidMount,
    MountChanged,
    CapacityUnavailable,
};

/// Probe only the exact mounted filesystem represented by `mount_id`.
/// Do not let a replaced mount at the same path supply another disk's stats.
/// The O_NONBLOCK open avoids blocking the Wayland thread; filesystem calls
/// themselves still run on the worker and may be slow on unhealthy media.
pub fn probe(path: []const u8, mount_id: u64) Error!Capacity {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (mount_id == 0 or path.len == 0 or path[0] != '/') return error.InvalidMount;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidMount;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zpath = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.InvalidMount;
    const linux = std.os.linux;
    const fd_raw = linux.open(zpath, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
    if (linux.errno(fd_raw) != .SUCCESS) return error.CapacityUnavailable;
    const fd: c_int = @intCast(fd_raw);
    defer _ = std.c.close(fd);

    if (!matchesMount(mounts.idOfFd(fd), mount_id)) return error.MountChanged;

    // fstatvfs accepts the already-verified descriptor, not a path that can
    // be redirected to a different mount before the capacity query.
    var stats: c.struct_statvfs = undefined;
    if (c.fstatvfs(fd, &stats) != 0) return error.CapacityUnavailable;
    if (!matchesMount(mounts.idOfFd(fd), mount_id)) return error.MountChanged;

    const block_size: u128 = @intCast(if (stats.f_frsize != 0) stats.f_frsize else stats.f_bsize);
    return .{
        .total = checkedBytes(stats.f_blocks, block_size) orelse return error.CapacityUnavailable,
        .free = checkedBytes(stats.f_bfree, block_size) orelse return error.CapacityUnavailable,
        .available = checkedBytes(stats.f_bavail, block_size) orelse return error.CapacityUnavailable,
    };
}

pub fn matchesMount(actual: ?u64, wanted: u64) bool {
    return wanted != 0 and actual != null and actual.? == wanted;
}

fn checkedBytes(blocks: anytype, block_size: u128) ?u64 {
    const product = std.math.mul(u128, @as(u128, @intCast(blocks)), block_size) catch return null;
    return std.math.cast(u64, product);
}

test "volume capacity computes used space from total and free, not user-available blocks" {
    const value: Capacity = .{ .total = 1000, .free = 250, .available = 200 };
    try std.testing.expectEqual(@as(u64, 750), value.used());
    const inconsistent: Capacity = .{ .total = 10, .free = 20, .available = 0 };
    try std.testing.expectEqual(@as(u64, 0), inconsistent.used());
}

test "mount identity mismatch and unavailable identity are never accepted" {
    try std.testing.expect(matchesMount(42, 42));
    try std.testing.expect(!matchesMount(43, 42));
    try std.testing.expect(!matchesMount(null, 42));
    try std.testing.expect(!matchesMount(42, 0));
}

test "capacity block multiplication rejects overflow" {
    try std.testing.expectEqual(@as(?u64, 4096), checkedBytes(@as(u64, 4), 1024));
    try std.testing.expectEqual(null, checkedBytes(std.math.maxInt(u64), 4096));
}

test "volume capacity refuses invalid or unsupported mount requests" {
    try std.testing.expectError(if (builtin.os.tag == .linux) error.InvalidMount else error.UnsupportedPlatform, probe("", 1));
    try std.testing.expectError(if (builtin.os.tag == .linux) error.InvalidMount else error.UnsupportedPlatform, probe("/mnt/disk", 0));
    if (builtin.os.tag != .linux) try std.testing.expectError(error.UnsupportedPlatform, probe("/mnt/disk", 1));
}
