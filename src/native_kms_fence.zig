//! Read-only, bounded sync-file timestamp probe for physical KMS profiling.
//! Never wait for a fence and never alter the reservation object.
const std = @import("std");
const builtin = @import("builtin");
const Timing = @import("native_kms_timing.zig");

// Linux UAPI linux/sync_file.h. Keep the ioctl layout independent of
// translate-c and the set of headers on the build host.
const FenceInfo = extern struct {
    obj_name: [32]u8,
    driver_name: [32]u8,
    status: i32,
    flags: u32,
    timestamp_ns: u64,
};
const FileInfo = extern struct {
    name: [32]u8 = @splat(0),
    status: i32 = 0,
    flags: u32 = 0,
    num_fences: u32 = 0,
    pad: u32 = 0,
    sync_fence_info: u64 = 0,
};
comptime {
    std.debug.assert(@sizeOf(FenceInfo) == 80);
    std.debug.assert(@sizeOf(FileInfo) == 56);
}

fn query(fd: c_int, info: *FileInfo) bool {
    if (builtin.os.tag != .linux) return false;
    const request = std.os.linux.IOCTL.IOWR('>', 4, FileInfo);
    while (true) {
        const result = std.c.ioctl(fd, @bitCast(request), info);
        if (result >= 0) return true;
        if (std.c.errno(result) != .INTR) return false;
    }
}

pub fn observe(fd: c_int) Timing.FenceObservation {
    var info: FileInfo = .{};
    if (!query(fd, &info)) return .query_failed;
    if (info.status < 0) return .failed;
    if (info.status == 0) return .active;
    var fences: [16]FenceInfo = undefined;
    if (info.num_fences == 0 or info.num_fences > fences.len) return .untimed;
    const count = info.num_fences;
    info.sync_fence_info = @intFromPtr(&fences);
    if (!query(fd, &info) or info.num_fences != count) return .query_failed;
    if (info.status < 0) return .failed;
    if (info.status == 0) return .active;
    var latest: u64 = 0;
    for (fences[0..count]) |fence| {
        if (fence.status < 0) return .failed;
        if (fence.status == 0) return .active;
        if (fence.timestamp_ns == 0) return .untimed;
        latest = @max(latest, fence.timestamp_ns);
    }
    return .{ .signaled = latest };
}
