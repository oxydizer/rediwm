//! Physical pointer event to accepted hardware cursor move, not photon timing.
//! A later position replaces an unsubmitted position, not a button event.
const std = @import("std");
const quantum = 250 * std.time.ns_per_us;

pub const Key = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    revision: u64,
};

const Histogram = struct {
    count: u64 = 0,
    sum: u64 = 0,
    max: u64 = 0,
    bins: [257]u64 = @splat(0),

    fn add(self: *Histogram, ns: u64) void {
        self.count += 1;
        self.sum +|= ns;
        self.max = @max(self.max, ns);
        self.bins[@intCast(@min(ns / quantum, self.bins.len - 1))] += 1;
    }

    fn upperUs(self: *const Histogram, percentile: u64) u64 {
        if (self.count == 0) return 0;
        const rank = self.count - self.count * (100 - percentile) / 100;
        var seen: u64 = 0;
        for (self.bins, 0..) |count, i| {
            seen += count;
            if (seen >= rank) return if (i == self.bins.len - 1)
                self.max / 1000 + @intFromBool(self.max % 1000 != 0)
            else
                (@as(u64, @intCast(i)) + 1) * quantum / 1000;
        }
        unreachable;
    }

    fn meanUs(self: *const Histogram) u64 {
        return if (self.count == 0) 0 else self.sum / self.count / 1000;
    }
};

const Mark = struct { key: Key, event_ns: u64, dispatch_ns: u64, seated_ns: u64, dragging: bool };

const Bucket = struct {
    events: u64 = 0,
    excluded: u64 = 0,
    noop: u64 = 0,
    coalesced: u64 = 0,
    abandoned: u64 = 0,
    invalid: u64 = 0,
    fast: u64 = 0,
    fast_pending: u64 = 0,
    fast_rejected: u64 = 0,
    elapsed: Histogram = .{},
    dispatch: Histogram = .{},
    seat: Histogram = .{},
    after_seat: Histogram = .{},
};

pub const Trace = struct {
    latest: ?Mark = null,
    buckets: [2]Bucket = @splat(.{}),

    fn bucket(self: *Trace, dragging: bool) *Bucket {
        return &self.buckets[@intFromBool(dragging)];
    }

    pub fn observe(self: *Trace, desired: ?Key, applied: Key, event_ns: u64, dispatch_ns: u64, seated_ns: u64, dragging: bool) bool {
        const stats = self.bucket(dragging);
        stats.events += 1;
        const key = desired orelse {
            stats.excluded += 1;
            self.stop();
            return false;
        };
        if (self.latest) |old| {
            if (std.meta.eql(old.key, key)) {
                stats.noop += 1;
                return false;
            }
            self.bucket(old.dragging).coalesced += 1;
            self.latest = null;
        }
        if (std.meta.eql(key, applied)) {
            stats.noop += 1;
            return false;
        }
        if (event_ns == 0 or event_ns > dispatch_ns or dispatch_ns > seated_ns) {
            stats.invalid += 1;
            return false;
        }
        self.latest = .{ .key = key, .event_ns = event_ns, .dispatch_ns = dispatch_ns, .seated_ns = seated_ns, .dragging = dragging };
        return true;
    }

    pub fn rejected(self: *Trace) void {
        if (self.latest) |mark| self.bucket(mark.dragging).fast_rejected += 1;
    }

    pub fn accepted(self: *Trace, key: Key, at: u64, immediate: bool, pending: bool) void {
        const mark = self.latest orelse return;
        if (!std.meta.eql(mark.key, key)) return;
        self.latest = null;
        const stats = self.bucket(mark.dragging);
        if (at < mark.seated_ns) {
            stats.invalid += 1;
            return;
        }
        if (immediate) {
            stats.fast += 1;
            if (pending) stats.fast_pending += 1;
        }
        stats.elapsed.add(at - mark.event_ns);
        stats.dispatch.add(mark.dispatch_ns - mark.event_ns);
        stats.seat.add(mark.seated_ns - mark.dispatch_ns);
        stats.after_seat.add(at - mark.seated_ns);
    }

    pub fn stop(self: *Trace) void {
        if (self.latest) |mark| self.bucket(mark.dragging).abandoned += 1;
        self.latest = null;
    }

    pub fn report(self: *const Trace, head: u32, connector: u32, enabled: bool) void {
        for (&self.buckets, 0..) |*stats, drag| {
            const elapsed = &stats.elapsed;
            std.debug.print("clint-cursor head={d} connector={d} dragging={d} immediate={d} events={d} excluded={d} noop={d} coalesced={d} abandoned={d} invalid={d} accepted={d} fast={d} fast_pending={d} fast_rejected={d} mean_us={d} p95_upper_us={d} p99_upper_us={d} max_us={d} dispatch_mean_us={d} dispatch_p95_upper_us={d} seat_mean_us={d} seat_p95_upper_us={d} after_seat_mean_us={d} after_seat_p95_upper_us={d}\n", .{
                head, connector, drag, @intFromBool(enabled), stats.events, stats.excluded, stats.noop, stats.coalesced, stats.abandoned, stats.invalid, elapsed.count, stats.fast, stats.fast_pending, stats.fast_rejected, elapsed.meanUs(), elapsed.upperUs(95), elapsed.upperUs(99), elapsed.max / 1000, stats.dispatch.meanUs(), stats.dispatch.upperUs(95), stats.seat.meanUs(), stats.seat.upperUs(95), stats.after_seat.meanUs(), stats.after_seat.upperUs(95),
            });
        }
    }
};

test "coalesced positions, real accepted move and split timing" {
    var trace: Trace = .{};
    const old: Key = .{ .x = 0, .y = 0, .width = 16, .height = 16, .revision = 1 };
    var first = old;
    first.x = 1;
    var second = first;
    second.x = 2;
    try std.testing.expect(trace.observe(first, old, 1000, 2000, 3000, false));
    try std.testing.expect(!trace.observe(first, old, 4000, 5000, 6000, false));
    try std.testing.expect(trace.observe(second, old, 7000, 8000, 9000, true));
    trace.accepted(first, 10000, false, false);
    trace.accepted(second, 11000, true, true);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[0].coalesced);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[0].noop);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[1].fast_pending);
    try std.testing.expectEqual(@as(u64, 4000), trace.buckets[1].elapsed.sum);
    try std.testing.expectEqual(@as(u64, 2000), trace.buckets[1].after_seat.sum);
}

test "reject invalid clock, excluded or retired positions, and no-op" {
    var trace: Trace = .{};
    const old: Key = .{ .x = 0, .y = 0, .width = 16, .height = 16, .revision = 1 };
    var next = old;
    next.x = 3;
    try std.testing.expect(!trace.observe(old, old, 1000, 2000, 3000, false));
    try std.testing.expect(!trace.observe(next, old, 3000, 2000, 4000, false));
    try std.testing.expect(trace.observe(next, old, 5000, 6000, 7000, false));
    trace.rejected();
    try std.testing.expect(!trace.observe(null, old, 8000, 9000, 10000, true));
    trace.accepted(next, 11000, false, false);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[0].invalid);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[0].abandoned);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[0].fast_rejected);
    try std.testing.expectEqual(@as(u64, 1), trace.buckets[1].excluded);
    try std.testing.expectEqual(@as(u64, 0), trace.buckets[0].elapsed.count);
}
