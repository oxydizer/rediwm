//! Fence exchange with DMA-BUF implicit synchronization, the Zig side of
//! `dmabuf_sync.h`. That header tests `__has_include`, which translate-c
//! always answers with no, so it must not be translated.
const std = @import("std");
const builtin = @import("builtin");

const SyncFile = extern struct { flags: u32, fd: c_int };
const access_read: u32 = 1 << 0;
const access_write: u32 = 1 << 1;

fn exchange(comptime request: u32, fd: c_int, file: *SyncFile) bool {
    while (true) {
        const result = std.c.ioctl(fd, @bitCast(request), file);
        if (result >= 0) return true;
        if (std.c.errno(result) != .INTR) return false;
    }
}

/// A sync file that signals once `fd` is ready for this access. The caller
/// closes it.
pub fn exportFence(fd: c_int, write_access: bool) ?c_int {
    if (builtin.os.tag != .linux) return null;
    var file: SyncFile = .{ .flags = if (write_access) access_write else access_read, .fd = -1 };
    if (!exchange(std.os.linux.IOCTL.IOWR('b', 2, SyncFile), fd, &file) or file.fd < 0) return null;
    return file.fd;
}

/// Later implicit users wait for `fence`, which stays with the caller.
pub fn importFence(fd: c_int, fence: c_int, write_access: bool) bool {
    if (builtin.os.tag != .linux) return false;
    var file: SyncFile = .{ .flags = if (write_access) access_write else access_read, .fd = fence };
    return exchange(std.os.linux.IOCTL.IOW('b', 3, SyncFile), fd, &file);
}
