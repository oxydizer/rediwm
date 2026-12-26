//! Private benchmark movement-to-primary-page-flip correlation.
//! This is not input-device latency or click-to-photon latency. A new scene
//! mutation supersedes an unsubmitted mutation, never an in-flight flip.
const std = @import("std");
const quantum = 250 * std.time.ns_per_us;

const Histogram = struct {
    count: u64 = 0,
    sum_ns: u64 = 0,
    max_ns: u64 = 0,
    bins: [257]u64 = @splat(0),

    fn add(self: *Histogram, ns: u64) void {
        self.count += 1;
        self.sum_ns +|= ns;
        self.max_ns = @max(self.max_ns, ns);
        const bin: usize = @intCast(@min(ns / quantum, self.bins.len - 1));
        self.bins[bin] += 1;
    }

    fn upperUs(self: *const Histogram, percentile: u64) u64 {
        if (self.count == 0) return 0;
        const rank = self.count - self.count * (100 - percentile) / 100;
        var seen: u64 = 0;
        for (self.bins, 0..) |count, i| {
            seen += count;
            if (seen >= rank) return if (i == self.bins.len - 1)
                self.max_ns / 1000 + @intFromBool(self.max_ns % 1000 != 0)
            else
                (@as(u64, @intCast(i)) + 1) * quantum / 1000;
        }
        unreachable;
    }
};

const phase_bins = 8;
const unknown_phase = phase_bins;

// Last actual kernel presentation, extrapolated by at most four refresh
// periods in this fixed-refresh experiment. Near-future AMD timestamps
// are classified into the end of the preceding refresh.
fn phaseBin(request_ns: u64, last_ns: u64, period_ns: u64) usize {
    if (last_ns == 0 or period_ns == 0 or request_ns > last_ns +| (period_ns *| 4)) return unknown_phase;
    const offset = if (request_ns >= last_ns)
        (request_ns - last_ns) % period_ns
    else blk: {
        if (last_ns - request_ns > @min(period_ns, std.time.ns_per_ms)) return unknown_phase;
        break :blk (period_ns - (last_ns - request_ns)) % period_ns;
    };
    return @intCast(offset * phase_bins / period_ns);
}

const Phase = struct {
    arrivals: u64 = 0,
    presented: u64 = 0,
    busy: u64 = 0,
    ipc_sum_ns: u64 = 0,
    before_queue_sum_ns: u64 = 0,
    queued_sum_ns: u64 = 0,
};

const Bucket = struct {
    requests: u64 = 0,
    noop: u64 = 0,
    coalesced: u64 = 0,
    invalid: u64 = 0,
    abandoned: u64 = 0,
    latency: Histogram = .{},
    ipc_latency: Histogram = .{},
    publish: Histogram = .{},
    before_queue: Histogram = .{},
    queued: Histogram = .{},
    phases: [phase_bins + 1]Phase = @splat(.{}),
};
const Mark = struct {
    at_ns: u64,
    request_ns: u64,
    recording: bool,
    published_ns: u64 = 0,
    queue_ns: u64 = 0,
    phase: usize = unknown_phase,
};

pub const Trace = struct {
    phases: [2]Bucket = @splat(.{}),
    latest: ?Mark = null,
    inflight: ?Mark = null,
    last_vblank_ns: u64 = 0,
    period_ns: u64 = 0,

    fn bucket(self: *Trace, recording: bool) *Bucket {
        return &self.phases[@intFromBool(recording)];
    }

    pub fn move(self: *Trace, at_ns: u64, request_ns: u64, changed: bool, recording: bool, busy: bool) void {
        const stats = self.bucket(recording);
        stats.requests += 1;
        if (!changed) {
            stats.noop += 1;
            return;
        }
        if (self.latest) |old| self.bucket(old.recording).coalesced += 1;
        const bin = phaseBin(request_ns, self.last_vblank_ns, self.period_ns);
        stats.phases[bin].arrivals += 1;
        if (busy) stats.phases[bin].busy += 1;
        self.latest = .{ .at_ns = at_ns, .request_ns = request_ns, .recording = recording, .phase = bin };
    }

    pub fn publish(self: *Trace, at_ns: u64, damaged: bool) void {
        if (self.latest) |*mark| {
            if (mark.published_ns != 0) return;
            if (!damaged or mark.request_ns == 0 or mark.request_ns > mark.at_ns or at_ns < mark.at_ns) {
                self.bucket(mark.recording).invalid += 1;
                self.latest = null;
                return;
            }
            mark.published_ns = at_ns;
        }
    }

    pub fn accepted(self: *Trace, composed_damage: bool, queue_ns: u64) void {
        var mark = self.latest orelse return;
        // A callback-only submission before publication cannot claim the move.
        if (mark.published_ns == 0) return;
        self.latest = null;
        if (!composed_damage or self.inflight != null or queue_ns < mark.published_ns) {
            self.bucket(mark.recording).invalid += 1;
            return;
        }
        mark.queue_ns = queue_ns;
        self.inflight = mark;
    }

    pub fn presented(self: *Trace, kernel_ns: u64, callback_ns: u64) void {
        self.last_vblank_ns = kernel_ns;
        const mark = self.inflight orelse return;
        self.inflight = null;
        const stats = self.bucket(mark.recording);
        // Existing KMS diagnostics observe a small signed callback/kernel clock
        // offset on AMD. Reject impossible origin order or >1ms clock error,
        // not the ordinary sub-millisecond signed difference.
        if (kernel_ns < mark.queue_ns or callback_ns == 0 or kernel_ns > callback_ns +| std.time.ns_per_ms) {
            stats.invalid += 1;
            return;
        }
        stats.latency.add(kernel_ns - mark.at_ns);
        stats.ipc_latency.add(kernel_ns - mark.request_ns);
        stats.publish.add(mark.published_ns - mark.at_ns);
        stats.before_queue.add(mark.queue_ns - mark.request_ns);
        stats.queued.add(kernel_ns - mark.queue_ns);
        const phase = &stats.phases[mark.phase];
        phase.presented += 1;
        phase.ipc_sum_ns +|= kernel_ns - mark.request_ns;
        phase.before_queue_sum_ns +|= mark.queue_ns - mark.request_ns;
        phase.queued_sum_ns +|= kernel_ns - mark.queue_ns;
    }

    pub fn stop(self: *Trace) void {
        if (self.latest) |mark| self.bucket(mark.recording).abandoned += 1;
        if (self.inflight) |mark| self.bucket(mark.recording).abandoned += 1;
        self.latest = null;
        self.inflight = null;
    }

    pub fn report(self: *const Trace, head: u32, connector: u32) void {
        for (&self.phases, 0..) |*stats, i| {
            const h = &stats.latency;
            const p = &stats.publish;
            const ipc = &stats.ipc_latency;
            std.debug.print("clint-move-latency head={d} connector={d} recording={d} requests={d} noop={d} coalesced={d} invalid={d} abandoned={d} presented={d} mean_us={d} p50_upper_us={d} p95_upper_us={d} p99_upper_us={d} max_us={d} publish_mean_us={d} publish_p95_upper_us={d} ipc_mean_us={d} ipc_p50_upper_us={d} ipc_p95_upper_us={d} ipc_p99_upper_us={d} ipc_max_us={d}\n",
                .{ head, connector, i, stats.requests, stats.noop, stats.coalesced, stats.invalid, stats.abandoned, h.count,
                   if (h.count == 0) 0 else h.sum_ns / h.count / 1000, h.upperUs(50), h.upperUs(95), h.upperUs(99), h.max_ns / 1000,
                   if (p.count == 0) 0 else p.sum_ns / p.count / 1000, p.upperUs(95),
                   if (ipc.count == 0) 0 else ipc.sum_ns / ipc.count / 1000, ipc.upperUs(50), ipc.upperUs(95), ipc.upperUs(99), ipc.max_ns / 1000 });
            const before = &stats.before_queue;
            const queued = &stats.queued;
            std.debug.print("clint-move-stage head={d} connector={d} recording={d} samples={d} before_queue_mean_us={d} before_queue_p95_upper_us={d} queued_mean_us={d} queued_p95_upper_us={d}\n",
                .{ head, connector, i, h.count,
                   if (h.count == 0) 0 else before.sum_ns / h.count / 1000, before.upperUs(95),
                   if (h.count == 0) 0 else queued.sum_ns / h.count / 1000, queued.upperUs(95) });
            for (&stats.phases, 0..) |*phase, bin| {
                const count = phase.presented;
                std.debug.print("clint-move-phase head={d} connector={d} recording={d} bin={d} arrivals={d} busy={d} presented={d} ipc_mean_us={d} before_queue_mean_us={d} queued_mean_us={d}\n",
                    .{ head, connector, i, bin, phase.arrivals, phase.busy, count,
                       if (count == 0) 0 else phase.ipc_sum_ns / count / 1000,
                       if (count == 0) 0 else phase.before_queue_sum_ns / count / 1000,
                       if (count == 0) 0 else phase.queued_sum_ns / count / 1000 });
            }
        }
    }
};

test "only the published move belongs to the accepted frame; preserve in-flight association" {
    var trace: Trace = .{};
    trace.move(1000, 900, true, false, false);
    trace.move(2000, 1900, true, false, false);
    trace.accepted(true, 2500); // request_frame before scene publication
    try std.testing.expect(trace.inflight == null);
    trace.publish(3000, true);
    trace.accepted(true, 3100);
    trace.move(4000, 3900, true, true, false);
    trace.publish(5000, true);
    trace.presented(6000, 6000);
    trace.accepted(true, 6100);
    trace.presented(8000, 8000);
    try std.testing.expectEqual(@as(u64, 1), trace.phases[0].coalesced);
    try std.testing.expectEqual(@as(u64, 4000), trace.phases[0].latency.sum_ns);
    try std.testing.expectEqual(@as(u64, 4000), trace.phases[1].latency.sum_ns);
    try std.testing.expectEqual(@as(u64, 4100), trace.phases[1].ipc_latency.sum_ns);
}

test "account for noops, invalid damage, invalid clocks, and abandoned movements" {
    var trace: Trace = .{};
    trace.move(1000, 900, false, false, false);
    trace.move(1000, 900, true, false, false);
    trace.publish(2000, false);
    trace.move(3000, 2900, true, false, false);
    trace.publish(4000, true);
    trace.accepted(false, 4100);
    trace.move(5000, 4900, true, false, false);
    trace.publish(6000, true);
    trace.accepted(true, 6100);
    trace.presented(5500, 7000);
    trace.move(8000, 7900, true, false, false);
    trace.publish(9000, true);
    trace.accepted(true, 9100);
    trace.move(10000, 9900, true, false, false);
    trace.stop();
    try std.testing.expectEqual(@as(u64, 6), trace.phases[0].requests);
    try std.testing.expectEqual(@as(u64, 1), trace.phases[0].noop);
    try std.testing.expectEqual(@as(u64, 3), trace.phases[0].invalid);
    try std.testing.expectEqual(@as(u64, 2), trace.phases[0].abandoned);
    try std.testing.expectEqual(@as(u64, 0), trace.phases[0].latency.count);
}

test "histogram reports upper bounds including overflow" {
    var h: Histogram = .{};
    for (0..99) |_| h.add(1_500_000);
    h.add(80_000_001);
    try std.testing.expectEqual(@as(u64, 1750), h.upperUs(50));
    try std.testing.expectEqual(@as(u64, 1750), h.upperUs(99));
    try std.testing.expectEqual(@as(u64, 80001), h.upperUs(100));
}


test "phase bins and stage split retain actual arrival and pre-ioctl timing" {
    var trace: Trace = .{ .period_ns = 16000, .last_vblank_ns = 100000 };
    try std.testing.expectEqual(@as(usize, 0), phaseBin(100000, 100000, 16000));
    try std.testing.expectEqual(@as(usize, 7), phaseBin(99000, 100000, 16000));
    try std.testing.expectEqual(@as(usize, 4), phaseBin(124000, 100000, 16000));
    try std.testing.expectEqual(@as(usize, unknown_phase), phaseBin(200000, 100000, 16000));
    trace.move(105000, 104100, true, false, true);
    trace.publish(105100, true);
    trace.accepted(true, 110000);
    trace.presented(116000, 116100);
    const stats = trace.phases[0];
    try std.testing.expectEqual(@as(u64, 1), stats.phases[2].arrivals);
    try std.testing.expectEqual(@as(u64, 1), stats.phases[2].busy);
    try std.testing.expectEqual(@as(u64, 1), stats.phases[2].presented);
    try std.testing.expectEqual(@as(u64, 5900), stats.before_queue.sum_ns);
    try std.testing.expectEqual(@as(u64, 6000), stats.queued.sum_ns);
    try std.testing.expectEqual(stats.ipc_latency.sum_ns, stats.before_queue.sum_ns + stats.queued.sum_ns);
}
