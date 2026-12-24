//! Opt-in, allocation-free physical KMS measurements. Only the kernel's
//! presentation timestamp and sequence describe scanout. Idle sequence gaps
//! are not missed frames; nominal-refresh deadline estimates are diagnostic.
const std = @import("std");
const ms = std.time.ns_per_ms;
const tolerance = ms;

const Metric = struct {
    count: u64 = 0,
    total_ns: u64 = 0,
    max_ns: u64 = 0,
    // Whole millisecond bins; the last bin includes all samples >= 64 ms.
    bins: [65]u64 = @splat(0),

    fn add(self: *Metric, elapsed: u64) void {
        self.count +|= 1;
        self.total_ns +|= elapsed;
        self.max_ns = @max(self.max_ns, elapsed);
        const index: usize = @intCast(@min(elapsed / ms, self.bins.len - 1));
        self.bins[index] +|= 1;
    }

    fn meanUs(self: Metric) u64 {
        return if (self.count == 0) 0 else self.total_ns / self.count / 1000;
    }

    fn p95UpperUs(self: Metric) u64 {
        if (self.count == 0) return 0;
        const rank = self.count - self.count / 20;
        var cumulative: u64 = 0;
        for (self.bins, 0..) |count, index| {
            cumulative +|= count;
            if (cumulative >= rank) return if (index == self.bins.len - 1)
                self.max_ns / 1000 + @as(u64, @intFromBool(self.max_ns % 1000 != 0))
            else
                (@as(u64, @intCast(index)) + 1) * 1000;
        }
        unreachable;
    }
};

pub const Outcome = enum { failed, kept, modeset, gpu, bypass, software };
const Pending = struct { begin_ns: u64, queue_ns: u64 };
const Presentation = struct {
    sequence: u64,
    time_ns: u64,
    callback_ns: u64,
    deadline_clock: bool,
    near_future: bool,
};

pub const Trace = struct {
    started_ns: u64 = 0,
    refresh_mhz: u32 = 0,
    period_ns: u64 = 0,
    attempt_ns: u64 = 0,
    queue_ns: u64 = 0,
    pending: ?Pending = null,
    previous: ?Presentation = null,
    publishes: u64 = 0,
    coalesced: u64 = 0,
    requests: u64 = 0,
    attempts: u64 = 0,
    kept: u64 = 0,
    modesets: u64 = 0,
    failed: u64 = 0,
    queued: u64 = 0,
    completed: u64 = 0,
    abandoned: u64 = 0,
    gpu: u64 = 0,
    bypass: u64 = 0,
    software: u64 = 0,
    sequence_gaps: u64 = 0,
    sequence_pairs: u64 = 0,
    nonincreasing_sequences: u64 = 0,
    deadline_pairs: u64 = 0,
    near_future_pairs: u64 = 0,
    unclassified_gaps: u64 = 0,
    early_attempt_pairs: u64 = 0,
    early_queue_pairs: u64 = 0,
    early_attempt_gaps: u64 = 0,
    early_queue_gaps: u64 = 0,
    long_queue_waits: u64 = 0,
    invalid_clock: u64 = 0,
    invalid_submit: u64 = 0,
    missing_clock: u64 = 0,
    kernel_before_queue: u64 = 0,
    queue_ahead_max_ns: u64 = 0,
    kernel_after_callback: u64 = 0,
    kernel_ahead_max_ns: u64 = 0,
    submit_wall: Metric = .{},
    primary_wall: Metric = .{},
    queue_wait: Metric = .{},
    dispatch_lag: Metric = .{},
    dispatch_ahead: Metric = .{},

    pub fn init(started_ns: u64, refresh_mhz: u32) Trace {
        return .{
            .started_ns = started_ns,
            .refresh_mhz = refresh_mhz,
            .period_ns = if (refresh_mhz == 0) 0 else 1_000_000_000_000 / @as(u64, refresh_mhz),
        };
    }

    pub fn publish(self: *Trace, pending_flip: bool) void {
        self.publishes +|= 1;
        if (pending_flip) self.coalesced +|= 1;
    }

    pub fn request(self: *Trace) void {
        self.requests +|= 1;
    }

    pub fn begin(self: *Trace, now_ns: u64) void {
        self.attempt_ns = now_ns;
        self.queue_ns = 0;
    }

    // Called only after an accepted DRM submission, with the time immediately
    // before the ioctl. A failed GPU submission followed by software fallback
    // therefore records the accepted software request, not the failed one.
    pub fn accepted(self: *Trace, before_ns: u64) void {
        self.queue_ns = before_ns;
    }

    pub fn finish(self: *Trace, now_ns: u64, outcome: Outcome) void {
        self.attempts +|= 1;
        const valid_clock = self.attempt_ns != 0 and now_ns >= self.attempt_ns;
        if (valid_clock) {
            self.submit_wall.add(now_ns - self.attempt_ns);
        } else {
            self.invalid_clock +|= 1;
            self.invalid_submit +|= 1;
        }
        switch (outcome) {
            .failed => self.failed +|= 1,
            .kept => self.kept +|= 1,
            .modeset => self.modesets +|= 1,
            .gpu, .bypass, .software => {
                if (self.pending != null) self.abandoned +|= 1;
                self.pending = .{ .begin_ns = self.attempt_ns, .queue_ns = self.queue_ns };
                self.queued +|= 1;
                if (valid_clock) self.primary_wall.add(now_ns - self.attempt_ns);
                switch (outcome) {
                    .gpu => self.gpu +|= 1,
                    .bypass => self.bypass +|= 1,
                    .software => self.software +|= 1,
                    else => unreachable,
                }
            },
        }
    }

    pub fn presented(self: *Trace, sequence: u64, kernel_ns: u64, callback_ns: u64) void {
        const submitted = self.pending orelse return;
        self.pending = null;
        self.completed +|= 1;
        const queue_known = submitted.queue_ns != 0 and kernel_ns != 0;
        const callback_known = callback_ns != 0 and kernel_ns != 0;
        const queue_valid = queue_known and kernel_ns >= submitted.queue_ns;
        const callback_valid = callback_known and callback_ns >= kernel_ns;
        const valid = queue_valid and callback_valid;
        // A DRM vblank timestamp can slightly lead delivery of its event
        // (observed on physical Renoir). Preserve that signed discrepancy.
        // Accept only an explicitly bounded lead for guarded nominal-period
        // estimates, not for a nonnegative dispatch-latency measurement.
        const near_future = callback_known and callback_ns < kernel_ns and kernel_ns - callback_ns <= tolerance;
        const deadline_clock = queue_valid and (callback_valid or near_future) and
            submitted.begin_ns != 0 and submitted.queue_ns >= submitted.begin_ns and callback_ns >= submitted.queue_ns;
        // Validate each interval separately. A kernel timestamp preceding
        // submission may still give a usable callback-lag measurement.
        if (queue_valid) {
            const wait = kernel_ns - submitted.queue_ns;
            self.queue_wait.add(wait);
            if (self.period_ns != 0 and wait > self.period_ns +| tolerance) self.long_queue_waits +|= 1;
        } else if (queue_known) {
            self.kernel_before_queue +|= 1;
            self.queue_ahead_max_ns = @max(self.queue_ahead_max_ns, submitted.queue_ns - kernel_ns);
        }
        if (callback_valid) {
            self.dispatch_lag.add(callback_ns - kernel_ns);
        } else if (callback_known) {
            self.kernel_after_callback +|= 1;
            const ahead = kernel_ns - callback_ns;
            self.kernel_ahead_max_ns = @max(self.kernel_ahead_max_ns, ahead);
            self.dispatch_ahead.add(ahead);
        }
        if (!queue_known or !callback_known) self.missing_clock +|= 1;
        if (!valid) self.invalid_clock +|= 1;
        var forward = true;
        if (self.previous) |prior| {
            if (sequence > prior.sequence) {
                self.sequence_pairs +|= 1;
                const gap = sequence - prior.sequence - 1;
                self.sequence_gaps +|= gap;
                // Kernel sequence gaps are independent of the clock. Only
                // classify deadlines if both timestamps are usable, and the
                // next attempt began after the previous flip event. A slightly
                // early event may precede the previous estimated vblank.
                if (deadline_clock and prior.deadline_clock and kernel_ns > prior.time_ns and
                    self.period_ns > tolerance and submitted.begin_ns >= prior.callback_ns)
                {
                    self.deadline_pairs +|= 1;
                    if (near_future or prior.near_future) self.near_future_pairs +|= 1;
                    // A full 1 ms margin remains between a request deemed
                    // early and the nominal deadline. Late/idle pairs do not
                    // count as missed refreshes.
                    const cutoff = prior.time_ns +| (self.period_ns - tolerance);
                    if (submitted.begin_ns <= cutoff) {
                        self.early_attempt_pairs +|= 1;
                        self.early_attempt_gaps +|= gap;
                    }
                    if (submitted.queue_ns <= cutoff) {
                        self.early_queue_pairs +|= 1;
                        self.early_queue_gaps +|= gap;
                    }
                } else {
                    self.unclassified_gaps +|= gap;
                }
            } else {
                self.nonincreasing_sequences +|= 1;
                forward = false;
            }
        }
        self.previous = .{
            .sequence = sequence,
            .time_ns = kernel_ns,
            .callback_ns = callback_ns,
            .deadline_clock = deadline_clock and forward,
            .near_future = near_future,
        };
    }

    pub fn stop(self: *Trace) void {
        if (self.pending != null) {
            self.abandoned +|= 1;
            self.pending = null;
        }
    }

    pub fn report(self: *const Trace, head: u32, connector: u32, end_ns: u64) void {
        std.debug.print("clint-kms head={d} connector={d} refresh_mhz={d} elapsed_ms={d} publishes={d} coalesced={d} requests={d} attempts={d} kept={d} modesets={d} failed={d} queued={d} completed={d} abandoned={d} gpu={d} bypass={d} software={d} sequence_gaps={d} early_attempt_gaps={d} early_queue_gaps={d} long_queue_waits={d} invalid_clock={d} invalid_submit={d} missing_clock={d} kernel_before_queue={d} queue_ahead_max_us={d} kernel_after_callback={d} kernel_ahead_max_us={d}\n", .{
            head, connector, self.refresh_mhz, (end_ns -| self.started_ns) / ms, self.publishes, self.coalesced, self.requests, self.attempts, self.kept, self.modesets, self.failed, self.queued, self.completed, self.abandoned, self.gpu, self.bypass, self.software, self.sequence_gaps, self.early_attempt_gaps, self.early_queue_gaps, self.long_queue_waits, self.invalid_clock, self.invalid_submit, self.missing_clock, self.kernel_before_queue, self.queue_ahead_max_ns / 1000, self.kernel_after_callback, self.kernel_ahead_max_ns / 1000,
        });
        std.debug.print("clint-kms-deadlines head={d} connector={d} sequence_pairs={d} nonincreasing_sequences={d} deadline_pairs={d} near_future_pairs={d} unclassified_pairs={d} unclassified_gaps={d} early_attempt_pairs={d} early_queue_pairs={d} dispatch_ahead_samples={d} dispatch_ahead_mean_us={d} dispatch_ahead_max_us={d}\n", .{
            head, connector, self.sequence_pairs, self.nonincreasing_sequences, self.deadline_pairs, self.near_future_pairs, self.sequence_pairs -| self.deadline_pairs, self.unclassified_gaps, self.early_attempt_pairs, self.early_queue_pairs, self.dispatch_ahead.count, self.dispatch_ahead.meanUs(), self.dispatch_ahead.max_ns / 1000,
        });
        std.debug.print("clint-kms-latency head={d} connector={d} submit_samples={d} submit_mean_us={d} submit_p95_upper_us={d} submit_max_us={d} primary_samples={d} primary_mean_us={d} primary_p95_upper_us={d} primary_max_us={d} queue_samples={d} queue_mean_us={d} queue_p95_upper_us={d} queue_max_us={d} dispatch_samples={d} dispatch_mean_us={d} dispatch_p95_upper_us={d} dispatch_max_us={d}\n", .{
            head, connector, self.submit_wall.count, self.submit_wall.meanUs(), self.submit_wall.p95UpperUs(), self.submit_wall.max_ns / 1000, self.primary_wall.count, self.primary_wall.meanUs(), self.primary_wall.p95UpperUs(), self.primary_wall.max_ns / 1000, self.queue_wait.count, self.queue_wait.meanUs(), self.queue_wait.p95UpperUs(), self.queue_wait.max_ns / 1000, self.dispatch_lag.count, self.dispatch_lag.meanUs(), self.dispatch_lag.p95UpperUs(), self.dispatch_lag.max_ns / 1000,
        });
    }
};

fn flip(trace: *Trace, begin_ms: u64, queue_ms: u64, done_ms: u64, sequence: u64, present_ms: u64, callback_ms: u64) void {
    trace.begin(begin_ms * ms);
    trace.accepted(queue_ms * ms);
    trace.finish(done_ms * ms, .gpu);
    trace.presented(sequence, present_ms * ms, callback_ms * ms);
}

test "native KMS timing excludes idle gaps and separates early render and queue gaps" {
    var trace = Trace.init(100 * ms, 60_000);
    flip(&trace, 200, 201, 202, 10, 210, 211);
    flip(&trace, 1206, 1207, 1208, 70, 1210, 1211); // idle sequence gap
    try std.testing.expectEqual(@as(u64, 59), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.early_queue_gaps);
    flip(&trace, 1212, 1214, 1215, 72, 1243, 1244); // queued before the next nominal vblank
    flip(&trace, 1245, 1270, 1271, 74, 1277, 1278); // began early, queued late
    try std.testing.expectEqual(@as(u64, 61), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 3), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.early_attempt_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_pairs);
    try std.testing.expectEqual(@as(u64, 0), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.long_queue_waits);
    try std.testing.expectEqual(@as(u64, 4), trace.completed);
    try std.testing.expectEqual(@as(u64, 29 * ms), trace.queue_wait.max_ns);
    try std.testing.expectEqual(@as(u64, 1 * ms), trace.dispatch_lag.max_ns);
}

test "native KMS timing counts kept frames, cancellation and invalid clocks without inventing flips" {
    var trace = Trace.init(ms, 60_000);
    trace.publish(false);
    trace.publish(true);
    trace.request();
    trace.begin(2 * ms);
    trace.finish(3 * ms, .kept);
    trace.begin(4 * ms);
    trace.accepted(5 * ms);
    trace.finish(6 * ms, .software);
    trace.presented(4, 3 * ms, 7 * ms);
    trace.begin(8 * ms);
    trace.accepted(9 * ms);
    trace.finish(10 * ms, .bypass);
    trace.stop();
    trace.stop();
    try std.testing.expectEqual(@as(u64, 2), trace.publishes);
    try std.testing.expectEqual(@as(u64, 1), trace.coalesced);
    try std.testing.expectEqual(@as(u64, 1), trace.kept);
    try std.testing.expectEqual(@as(u64, 2), trace.queued);
    try std.testing.expectEqual(@as(u64, 1), trace.completed);
    try std.testing.expectEqual(@as(u64, 1), trace.abandoned);
    try std.testing.expectEqual(@as(u64, 1), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 0), trace.queue_wait.count);
    try std.testing.expectEqual(@as(u64, 1), trace.kernel_before_queue);
    try std.testing.expectEqual(@as(u64, 2 * ms), trace.queue_ahead_max_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.dispatch_lag.count);
    try std.testing.expectEqual(@as(u64, 4 * ms), trace.dispatch_lag.max_ns);
}

test "native KMS timing histogram is bounded and retains long stalls" {
    var metric: Metric = .{};
    for (0..19) |_| metric.add(2 * ms);
    metric.add(2000 * ms);
    try std.testing.expectEqual(@as(u64, 3000), metric.p95UpperUs());
    try std.testing.expectEqual(@as(u64, 2000 * ms), metric.max_ns);
    metric.add(2100 * ms);
    try std.testing.expectEqual(@as(u64, 2_100_000), metric.p95UpperUs());
}

test "native KMS timing preserves valid queue samples when the kernel reports a future vblank" {
    var trace = Trace.init(ms, 60_000);
    flip(&trace, 2, 3, 4, 10, 7, 6);
    try std.testing.expectEqual(@as(u64, 1), trace.kernel_after_callback);
    try std.testing.expectEqual(@as(u64, ms), trace.kernel_ahead_max_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.queue_wait.count);
    try std.testing.expectEqual(@as(u64, 0), trace.dispatch_lag.count);
    trace.begin(8 * ms);
    trace.finish(9 * ms, .gpu); // no accepted timestamp
    trace.presented(11, 10 * ms, 11 * ms);
    try std.testing.expectEqual(@as(u64, 1), trace.missing_clock);
    try std.testing.expectEqual(@as(u64, 2), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 1), trace.dispatch_lag.count);
}

test "native KMS timing classifies bounded early events without inventing positive dispatch lag" {
    var trace = Trace.init(ms, 60_000);
    const us = std.time.ns_per_us;
    trace.begin(100 * ms);
    trace.accepted(101 * ms);
    trace.finish(102 * ms, .gpu);
    trace.presented(10, 110 * ms, 110 * ms - 150 * us);

    // The next attempt starts after the event, but 100 us before the
    // previous estimated vblank. It must not be excluded on that basis.
    trace.begin(110 * ms - 100 * us);
    trace.accepted(111 * ms);
    trace.finish(112 * ms, .gpu);
    trace.presented(12, 143 * ms, 143 * ms - 170 * us);
    try std.testing.expectEqual(@as(u64, 1), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.near_future_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 0), trace.dispatch_lag.count);
    try std.testing.expectEqual(@as(u64, 2), trace.dispatch_ahead.count);
    try std.testing.expectEqual(@as(u64, 160), trace.dispatch_ahead.meanUs());

    // A larger lead is not a trustworthy deadline sample. The sequence gap
    // remains visible even when its timing cannot be classified.
    flip(&trace, 144, 145, 146, 14, 176, 174);
    flip(&trace, 177, 178, 179, 16, 210, 211);
    try std.testing.expectEqual(@as(u64, 3), trace.sequence_pairs);
    try std.testing.expectEqual(@as(u64, 3), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_pairs);
}

test "native KMS timing keeps raw sequence gaps when timestamps regress or are missing" {
    var trace = Trace.init(ms, 60_000);
    flip(&trace, 100, 101, 102, 10, 110, 111);
    trace.begin(112 * ms);
    trace.accepted(113 * ms);
    trace.finish(114 * ms, .gpu);
    trace.presented(12, 0, 115 * ms);
    flip(&trace, 116, 117, 118, 14, 120, 121);
    // This one has a usable queue interval but a non-increasing sequence.
    flip(&trace, 122, 123, 124, 14, 125, 126);
    try std.testing.expectEqual(@as(u64, 2), trace.sequence_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.nonincreasing_sequences);
    flip(&trace, 127, 128, 129, 16, 143, 144);
    try std.testing.expectEqual(@as(u64, 3), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.deadline_pairs);
}
