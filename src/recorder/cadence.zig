//! Optional absolute request cadence for the private DMA-BUF recorder.
//! One request at a time remains a hard constraint. Skip elapsed slots,
//! never issue catch-up requests in a loop. Use the prior target, not the
//! delayed dispatch time, as the origin of the next slot.
const std = @import("std");
pub const interval_ms: i64 = 33;

pub const Probe = struct {
    requests: u64 = 0,
    ready: u64 = 0,
    pool_busy: u64 = 0,
    skipped_slots: u64 = 0,
    late_sum_ms: u64 = 0,
    late_max_ms: u64 = 0,
    gaps: u64 = 0,
    gap_sum_ms: u64 = 0,
    gap_max_ms: u64 = 0,
    short_gaps: u64 = 0,
    long_gaps: u64 = 0,
    invalid_time: u64 = 0,
    last_presentation: ?i64 = null,

    pub fn issued(self: *Probe, due: i64, now: i64, grid: bool) i64 {
        self.requests += 1;
        const lateness: u64 = if (due > 0 and now > due) @intCast(now - due) else 0;
        self.late_sum_ms +|= lateness;
        self.late_max_ms = @max(self.late_max_ms, lateness);
        if (!grid or due <= 0) return now +| interval_ms;
        // Keep the next deadline strictly in the future. Missed slots are
        // retired; an outstanding request still blocks any additional request.
        const skipped = lateness / @as(u64, interval_ms);
        self.skipped_slots +|= skipped;
        return due +| (@as(i64, @intCast(skipped + 1)) *| interval_ms);
    }

    pub fn delivered(self: *Probe, presentation_ms: ?i64) void {
        self.ready += 1;
        const at = presentation_ms orelse {
            self.invalid_time += 1;
            self.last_presentation = null;
            return;
        };
        if (self.last_presentation) |last| {
            if (at <= last) {
                self.invalid_time += 1;
            } else {
                const gap: u64 = @intCast(at - last);
                self.gaps += 1;
                self.gap_sum_ms +|= gap;
                self.gap_max_ms = @max(self.gap_max_ms, gap);
                if (gap < 25) self.short_gaps += 1;
                if (gap > 40) self.long_gaps += 1;
            }
        }
        self.last_presentation = at;
    }

    pub fn report(self: *const Probe, grid: bool) void {
        std.debug.print("recorder-cadence grid={d} requests={d} ready={d} pool_busy={d} skipped_slots={d} late_mean_us={d} late_max_ms={d} gaps={d} gap_mean_us={d} gap_max_ms={d} short_gaps={d} long_gaps={d} invalid_time={d}\n",
            .{ @intFromBool(grid), self.requests, self.ready, self.pool_busy, self.skipped_slots,
               if (self.requests == 0) 0 else self.late_sum_ms *| 1000 / self.requests, self.late_max_ms,
               self.gaps, if (self.gaps == 0) 0 else self.gap_sum_ms *| 1000 / self.gaps,
               self.gap_max_ms, self.short_gaps, self.long_gaps, self.invalid_time });
    }
};

test "fixed grid does not accumulate one millisecond dispatch errors" {
    var probe: Probe = .{};
    var due = probe.issued(0, 1000, true);
    for (1..31) |i| {
        due = probe.issued(due, due + 1, true);
        try std.testing.expectEqual(1033 + @as(i64, @intCast(i)) * interval_ms, due);
    }
    try std.testing.expectEqual(@as(u64, 0), probe.skipped_slots);
    try std.testing.expectEqual(@as(i64, 1070), probe.issued(1033, 1037, false));
}

test "late frame retires elapsed grid slots without catch-up loop" {
    var probe: Probe = .{};
    try std.testing.expectEqual(@as(i64, 1132), probe.issued(1033, 1110, true));
    try std.testing.expectEqual(@as(u64, 2), probe.skipped_slots);
    try std.testing.expectEqual(@as(u64, 1), probe.requests);
}

test "presentation gap telemetry distinguishes short and long intervals" {
    var probe: Probe = .{};
    for ([_]?i64{ 100, 117, 150, 200, null, 267, 260 }) |stamp| probe.delivered(stamp);
    try std.testing.expectEqual(@as(u64, 7), probe.ready);
    try std.testing.expectEqual(@as(u64, 3), probe.gaps);
    try std.testing.expectEqual(@as(u64, 100), probe.gap_sum_ms);
    try std.testing.expectEqual(@as(u64, 1), probe.short_gaps);
    try std.testing.expectEqual(@as(u64, 1), probe.long_gaps);
    try std.testing.expectEqual(@as(u64, 2), probe.invalid_time);
}
