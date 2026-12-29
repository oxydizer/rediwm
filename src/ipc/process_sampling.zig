//! Request-driven sampling shared by both compositor IPC hosts. Only copied
//! window identities reach this worker; it never touches a live compositor.
const std = @import("std");
const protocol = @import("protocol.zig");
const proc = @import("../system_monitor/proc.zig");
const nowNs = @import("platform").clock.monotonicNs;

const Sample = struct { cpu: u64, start: u64, rss: u64 };

fn readSample(pid: i32) ?Sample {
    var buf: [4096]u8 = undefined;
    const stat = proc.readStat(pid, &buf) orelse return null;
    return .{ .cpu = stat.cpu, .start = stat.start, .rss = stat.rss };
}

/// Null is cancellation, an error is allocation failure. Process reuse
/// between samples is never reported as a running original process.
pub fn take(a: std.mem.Allocator, rows: []protocol.ProcessData, canceled: *const std.atomic.Value(bool)) !?u32 {
    const ticks = proc.ticksPerSecond();
    const page = proc.pageSize();
    const first = try a.alloc(?Sample, rows.len);
    defer a.free(first);
    const start_ns = nowNs();
    for (rows, first) |row, *sample| {
        if (canceled.load(.acquire)) return null;
        sample.* = readSample(row.pid);
    }
    if (rows.len > 0) {
        var delay: std.c.timespec = .{ .sec = 0, .nsec = 200_000_000 };
        while (std.c.nanosleep(&delay, &delay) != 0) {
            if (std.posix.errno(-1) != .INTR or canceled.load(.acquire)) break;
        }
    }
    const elapsed = nowNs() -| start_ns;
    for (rows, first) |*row, before| {
        if (canceled.load(.acquire)) return null;
        const after = readSample(row.pid) orelse continue;
        const prev = before orelse continue;
        if (prev.start != after.start) continue;
        row.running = true;
        row.start_ticks = after.start;
        if (page > 0) row.rss_bytes = std.math.mul(u64, after.rss, page) catch null;
        if (ticks > 0 and elapsed > 0 and after.cpu >= prev.cpu)
            row.cpu_percent = @as(f64, @floatFromInt(after.cpu - prev.cpu)) * 100 * 1_000_000_000 /
                (@as(f64, @floatFromInt(ticks)) * @as(f64, @floatFromInt(elapsed)));
    }
    if (canceled.load(.acquire)) return null;
    return @intCast(@min(elapsed / 1_000_000, std.math.maxInt(u32)));
}
