//! Benchmark-only resource observations. No production instrumentation.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c_gfx");
const walk = @import("platform").dirwalk;
const nowNs = @import("platform").clock.monotonicNs;

pub const Samples = struct {
    count: u64 = 0,
    failed: u64 = 0,
    fd_peak_sampled: usize = 0,
    observer_ns: u64 = 0,

    pub fn sample(self: *Samples) void {
        if (builtin.os.tag != .linux) return;
        const start = nowNs();
        defer self.observer_ns += nowNs() - start;
        const count = countDescriptors() catch {
            self.failed += 1;
            return;
        };
        self.count += 1;
        self.fd_peak_sampled = @max(self.fd_peak_sampled, count);
    }

    pub fn report(self: Samples, workload: []const u8) void {
        std.debug.print("BENCH,resources,{s},fd_samples,{d},fd_failed,{d},fd_peak_sampled,{d},observer_ns,{d}\n", .{
            workload, self.count, self.failed, self.fd_peak_sampled, self.observer_ns,
        });
    }
};

fn countDescriptors() !usize {
    const fd = c.open("/proc/self/fd", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (fd < 0) return error.ProcUnavailable;
    defer _ = c.close(fd);
    var buffer: [4096]u8 align(walk.buffer_align) = undefined;
    var reader = try walk.Reader.init(fd, &buffer);
    defer reader.deinit();
    var count: usize = 0;
    while (try reader.next()) |_| count += 1;
    // Exclude the descriptor used by this observer. Concurrent changes
    // make this a sample, not an atomic snapshot or a guaranteed peak.
    if (count == 0) return error.InvalidSample;
    return count - 1;
}

test "benchmark descriptor observer tracks open and closed descriptor" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const before = countDescriptors() catch return error.SkipZigTest;
    const fd = c.open("/dev/null", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    const during = countDescriptors() catch |err| {
        _ = c.close(fd);
        return err;
    };
    _ = c.close(fd);
    try std.testing.expectEqual(before + 1, during);
    try std.testing.expectEqual(before, try countDescriptors());
}

// libc getrusage uses the native ABI; keep the declaration in the translated
// libc module rather than duplicating its struct layout in Zig.
pub const Usage = struct {
    user_us: u64,
    system_us: u64,
    lifetime_peak_rss_kib: u64,

    pub fn read() !Usage {
        var value: c.struct_rusage = undefined;
        if (c.getrusage(c.RUSAGE_SELF, &value) != 0) return error.ResourceUsageUnavailable;
        // Zig's translated libc may flatten the anonymous struct grouping
        // ru_maxrss and subsequent resource counters. Avoid depending on a
        // translation-specific field name: the kernel ABI prefix is two
        // timeval values followed by the first long resource counter.
        // ru_maxrss is in KiB on Linux and FreeBSD.
        const usage_bytes: [*]const u8 = @ptrCast(&value);
        const peak_ptr: *const c_long = @ptrCast(@alignCast(
            usage_bytes + 2 * @sizeOf(c.struct_timeval),
        ));
        const peak_kib = peak_ptr.*;

        return .{
            .user_us = @as(u64, @intCast(value.ru_utime.tv_sec)) * 1_000_000 + @as(u64, @intCast(value.ru_utime.tv_usec)),
            .system_us = @as(u64, @intCast(value.ru_stime.tv_sec)) * 1_000_000 + @as(u64, @intCast(value.ru_stime.tv_usec)),
            .lifetime_peak_rss_kib = @intCast(peak_kib),
        };
    }

    pub fn reportSince(self: Usage, before: Usage, workload: []const u8) void {
        std.debug.print("BENCH,usage,{s},user_us,{d},system_us,{d},lifetime_peak_rss_before_kib,{d},lifetime_peak_rss_after_kib,{d}\n", .{
            workload, self.user_us -| before.user_us, self.system_us -| before.system_us,
            before.lifetime_peak_rss_kib, self.lifetime_peak_rss_kib,
        });
    }
};

test "benchmark process usage is monotonic" {
    const before = try Usage.read();
    const after = try Usage.read();
    try std.testing.expect(after.user_us >= before.user_us);
    try std.testing.expect(after.system_us >= before.system_us);
    try std.testing.expect(after.lifetime_peak_rss_kib >= before.lifetime_peak_rss_kib);
}
