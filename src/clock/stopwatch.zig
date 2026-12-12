//! Elapsed awake time, independent of the display frame rate.
const std = @import("std");

pub const max_laps = 256;

pub const Stopwatch = struct {
    started_ns: ?u64 = null,
    paused_ns: u64 = 0,
    laps: [max_laps]u64 = undefined,
    count: usize = 0,

    pub fn elapsed(self: *const Stopwatch, now_ns: u64) u64 {
        return self.paused_ns + if (self.started_ns) |start| now_ns -| start else 0;
    }

    pub fn toggle(self: *Stopwatch, now_ns: u64) void {
        if (self.started_ns != null) {
            self.paused_ns = self.elapsed(now_ns);
            self.started_ns = null;
        } else self.started_ns = now_ns;
    }

    pub fn lap(self: *Stopwatch, now_ns: u64) void {
        if (self.started_ns == null or self.count == self.laps.len) return;
        self.laps[self.count] = self.elapsed(now_ns);
        self.count += 1;
    }

    pub fn split(self: *const Stopwatch, index: usize) u64 {
        return self.laps[index] - if (index > 0) self.laps[index - 1] else 0;
    }
};

pub fn formatDuration(buf: []u8, seconds: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 }) catch "—";
}

pub fn formatElapsed(buf: []u8, ns: u64) []const u8 {
    var whole: [24]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}.{d:0>2}", .{ formatDuration(&whole, ns / std.time.ns_per_s), ns / (10 * std.time.ns_per_ms) % 100 }) catch "—";
}

test "lap splits exclude pauses and do not lose partial seconds" {
    var watch: Stopwatch = .{};
    const second = std.time.ns_per_s;
    watch.toggle(second);
    watch.lap(2 * second);
    watch.toggle(3 * second);
    watch.lap(10 * second);
    try std.testing.expectEqual(2 * second, watch.elapsed(100 * second));
    watch.toggle(101 * second);
    watch.lap(102 * second + 15 * std.time.ns_per_ms);
    try std.testing.expectEqual(2, watch.count);
    try std.testing.expectEqual(second, watch.split(0));
    try std.testing.expectEqual(2 * second + 15 * std.time.ns_per_ms, watch.split(1));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("00:00:03.01", formatElapsed(&buf, watch.laps[1]));
    try std.testing.expectEqualStrings("100:00:00.00", formatElapsed(&buf, 360000 * second));
}
