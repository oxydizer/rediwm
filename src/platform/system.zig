//! Facts about the running system that differ between operating systems.
const std = @import("std");
const builtin = @import("builtin");

/// Time since boot, suspended time included where the system counts it:
/// Linux's CLOCK_BOOTTIME, FreeBSD's CLOCK_UPTIME.
pub const boot_clock: std.posix.clockid_t = switch (builtin.os.tag) {
    .linux => .BOOTTIME,
    .freebsd => .UPTIME,
    else => @compileError("platform.system is not ported to this OS yet (docs/plans/freebsd.md, phase 1)"),
};

/// Memory the kernel estimates can be allocated without swapping. It is a
/// snapshot, not a reservation. Unsupported systems retain caller limits.
pub fn availableMemory() ?usize {
    if (builtin.os.tag != .linux) return null;
    const system = std.posix.system;
    const fd = system.open("/proc/meminfo", .{ .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    if (fd < 0) return null;
    defer _ = system.close(fd);
    var buf: [4096]u8 = undefined;
    const got = system.read(fd, &buf, buf.len);
    if (got <= 0) return null;
    return parseAvailableMemory(buf[0..@intCast(got)]);
}

fn parseAvailableMemory(info: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, info, '\n');
    while (lines.next()) |line| {
        const key = "MemAvailable:";
        if (!std.mem.startsWith(u8, line, key)) continue;
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        const kib = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, fields.next() orelse return null, "kB")) return null;
        return std.math.mul(usize, kib, 1024) catch null;
    }
    return null;
}

test "available-memory parser validates units and overflow" {
    try std.testing.expectEqual(@as(?usize, 4096 * 1024), parseAvailableMemory("MemTotal: 9999 kB\nMemAvailable: 4096 kB\n"));
    try std.testing.expect(parseAvailableMemory("MemFree: 4096 kB\n") == null);
    try std.testing.expect(parseAvailableMemory("MemAvailable: 4096 MB\n") == null);
    try std.testing.expect(parseAvailableMemory("MemAvailable: 18446744073709551615 kB\n") == null);
}

test "the boot clock reads a time" {
    var ts: std.posix.timespec = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.clock_gettime(boot_clock, &ts)));
    try std.testing.expect(ts.sec > 0);
}
