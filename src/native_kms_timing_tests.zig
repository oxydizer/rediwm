//! Timing and scheduling evidence from simulated page flips.

const std = @import("std");
const Origin = @import("native_repaint_origin.zig");
const ms = std.time.ns_per_ms;
const timing = @import("native_kms_timing.zig");
const Metric = timing.Metric;
const FenceObservation = timing.FenceObservation;
const mergeWriterEvidence = timing.mergeWriterEvidence;
const Guard = timing.Guard;
const GuardState = timing.GuardState;
const Availability = timing.Availability;
const Shadow = timing.Shadow;
const outlier_limit = timing.outlier_limit;
const SequenceSample = timing.SequenceSample;
const expectedNext = timing.expectedNext;
const Trace = timing.Trace;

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

test "native KMS timing counts async bypass once and breaks the refresh interval" {
    var trace = Trace.init(ms, 60_000);
    flip(&trace, 2, 3, 4, 10, 10, 11);
    // Controller.pageFlip returns on async acceptance before the ordinary
    // queue timestamp and target query. Only the callback completes it.
    trace.begin(12 * ms);
    trace.finish(13 * ms, .bypass);
    try std.testing.expectEqual(@as(u64, 1), trace.bypass);
    try std.testing.expectEqual(@as(u64, 1), trace.completed);
    trace.immediate();
    try std.testing.expectEqual(@as(u64, 2), trace.completed);
    try std.testing.expect(trace.pending == null);
    try std.testing.expectEqual(@as(u64, 1), trace.queue_wait.count);

    // Never bridge the immediate flip with a synthetic missed-vblank gap.
    flip(&trace, 58, 59, 60, 14, 77, 78);
    try std.testing.expectEqual(@as(u64, 0), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.deadline_pairs);
    flip(&trace, 79, 80, 81, 15, 94, 95);
    try std.testing.expectEqual(@as(u64, 1), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 4), trace.completed);
    try std.testing.expectEqual(@as(u64, 0), trace.abandoned);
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

test "queried next sequence requires a fresh clock and a whole millisecond after ioctl" {
    const period = 16 * ms;
    const sample: SequenceSample = .{ .sequence = 0xffff_ffff, .vblank_ns = 100 * ms, .queried_ns = 102 * ms };
    try std.testing.expectEqual(@as(?u32, 0), expectedNext(period, sample, 102 * ms, 115 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 102 * ms, 115 * ms + 1));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 101 * ms, 104 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 103 * ms, 102 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(0, sample, 102 * ms, 103 * ms));
    var ahead = sample;
    ahead.vblank_ns = 103 * ms + 1;
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, ahead, 102 * ms, 103 * ms));
    ahead.vblank_ns = 103 * ms;
    try std.testing.expectEqual(@as(?u32, 0), expectedNext(period, ahead, 102 * ms, 103 * ms));
}

test "target probe distinguishes matched late early and abandoned flips across sequence wrap" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    for ([_]u64{ 0x1_0000_0000, 0x1_0000_0002, 0x1_0000_0000 }, 0..) |observed, i| {
        const start = (100 + @as(u64, @intCast(i)) * 20) * ms;
        trace.begin(start);
        trace.recordTargetQuery(start, start + ms, true);
        trace.acceptedTarget(.{ .sequence = if (i == 2) 0x1_0000_0000 else 0xffff_ffff, .vblank_ns = start, .queried_ns = start + ms }, start + ms, start + 2 * ms);
        // Third event is earlier than its target, not a wrapped late event.
        trace.finish(start + 3 * ms, .gpu);
        trace.presented(observed, start + 16 * ms, start + 17 * ms);
    }
    trace.begin(180 * ms);
    trace.recordTargetQuery(180 * ms, 181 * ms, true);
    trace.acceptedTarget(.{ .sequence = 4, .vblank_ns = 180 * ms, .queried_ns = 181 * ms }, 181 * ms, 182 * ms);
    trace.finish(183 * ms, .gpu);
    trace.stop();
    trace.stop();
    trace.begin(200 * ms);
    trace.recordTargetQuery(200 * ms, 201 * ms, false);
    trace.acceptedTarget(null, 201 * ms, 202 * ms);
    trace.finish(203 * ms, .software);
    trace.presented(8, 210 * ms, 211 * ms);
    trace.begin(220 * ms);
    trace.acceptedTarget(.{ .sequence = 8, .vblank_ns = 220 * ms, .queried_ns = 221 * ms }, 221 * ms, 240 * ms);
    trace.finish(241 * ms, .gpu);
    trace.presented(10, 250 * ms, 251 * ms);
    try std.testing.expectEqual(@as(u64, 6), trace.queued);
    try std.testing.expectEqual(@as(u64, 4), trace.target_eligible);
    try std.testing.expectEqual(@as(u64, 1), trace.target_matched);
    try std.testing.expectEqual(@as(u64, 1), trace.target_later);
    try std.testing.expectEqual(@as(u64, 1), trace.target_earlier);
    try std.testing.expectEqual(@as(u64, 1), trace.target_abandoned);
    try std.testing.expectEqual(@as(u64, 2), trace.target_max_late);
    try std.testing.expectEqual(@as(u64, 1), trace.target_query_failed);
    try std.testing.expectEqual(@as(u64, 1), trace.target_guard_rejected);
}

test "outlier samples retain bounded per-submission capture and publication context" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    for (0..outlier_limit + 2) |i| {
        const start = (100 + @as(u64, @intCast(i)) * 40) * ms;
        const seq: u64 = @intCast(10 + i * 2);
        trace.recordPublication(start, start - ms, true);
        trace.begin(start + ms);
        trace.stages.capture_requested = true;
        trace.stages.capture_staged = i == 0;
        trace.stages.capture_submit_ns = ms;
        trace.acceptedTarget(.{ .sequence = seq, .vblank_ns = start, .queried_ns = start + 2 * ms }, start + 2 * ms, start + 3 * ms);
        trace.finish(start + 4 * ms, .gpu);
        // A newer publication while pending must not rewrite the old sample.
        trace.recordPublication(start + 8 * ms, start + 6 * ms, false);
        trace.presented(seq + 2, start + 33 * ms, start + 34 * ms);
    }
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.outlier_count);
    try std.testing.expectEqual(@as(usize, outlier_limit), trace.outlier_kept);
    // Only the first request actually staged an image.\n    try std.testing.expectEqual(@as(u64, 1), trace.capture_stage_wall.count);
    try std.testing.expectEqual(@as(u64, 1000), trace.capture_stage_wall.meanUs());
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.capture_late_targets);
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.offscreen_late_targets);
    const first = trace.outliers[0];
    try std.testing.expect(first.pending.stages.capture_staged);
    try std.testing.expect(first.pending.stages.publication.?.offscreen);
    try std.testing.expectEqual(@as(u64, ms), first.pending.stages.publication.?.render_ns);
    try std.testing.expectEqual(@as(i32, 1), first.late);
    try std.testing.expect(first.long_wait);
}

test "render fence timestamps distinguish ready late targets from GPU readiness misses" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    const observations = [_]FenceObservation{ .{ .signaled = 110 * ms }, .{ .signaled = 156 * ms }, .{ .signaled = 200 * ms }, .{ .signaled = 210 * ms }, .untimed, .active, .query_failed, .failed };
    for (observations, 0..) |observation, i| {
        const start = (100 + @as(u64, @intCast(i)) * 40) * ms;
        const seq: u64 = @intCast(10 + i * 2);
        trace.begin(start + ms);
        trace.acceptedTarget(.{ .sequence = seq, .vblank_ns = start, .queried_ns = start + 2 * ms }, start + 2 * ms, start + 3 * ms);
        trace.fenceExport(start + 3 * ms, start + 3 * ms + 1000, true);
        trace.finish(start + 4 * ms, .gpu);
        trace.fenceObserved(observation, start + 34 * ms, start + 34 * ms + 1000);
        trace.presented(seq + 2, start + 33 * ms, start + 34 * ms);
    }
    try std.testing.expectEqual(@as(u64, 8), trace.fence_attempts);
    try std.testing.expectEqual(@as(u64, 3), trace.fence_completion_wall.count);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_early_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_near_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_after_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_stale);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_untimed);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_active);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_query_failures);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_errors);
}

test "adaptive evidence is fresh only on a matched early writer fence" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    trace.begin(101 * ms);
    trace.acceptedTarget(.{ .sequence = 10, .vblank_ns = 100 * ms, .queried_ns = 102 * ms }, 102 * ms, 103 * ms);
    trace.fenceExport(103 * ms, 103 * ms + 1000, true);
    trace.finish(105 * ms, .gpu);
    trace.fenceObserved(.{ .signaled = 104 * ms }, 117 * ms, 117 * ms + 1000);
    trace.presented(11, 116 * ms + 666_667, 117 * ms);
    // The submit/capture work ran longer than the fence.
    try std.testing.expectEqual(@as(u64, 4 * ms), trace.adaptive_ready_ns);
    trace.begin(141 * ms);
    trace.acceptedTarget(.{ .sequence = 12, .vblank_ns = 140 * ms, .queried_ns = 142 * ms }, 142 * ms, 143 * ms);
    trace.finish(144 * ms, .gpu);
    trace.presented(13, 156 * ms + 666_667, 157 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
}

test "paired writer evidence requires every new plane to signal freshly" {
    const a: FenceObservation = .{ .signaled = 10 * ms };
    const b: FenceObservation = .{ .signaled = 12 * ms };
    try std.testing.expectEqualDeep(b, mergeWriterEvidence(a, b, 9 * ms));
    try std.testing.expectEqualDeep(FenceObservation.untimed, mergeWriterEvidence(a, b, 11 * ms));
    try std.testing.expectEqualDeep(FenceObservation.active, mergeWriterEvidence(a, .active, 9 * ms));
    try std.testing.expectEqualDeep(a, mergeWriterEvidence(.not_requested, a, 9 * ms));
}

test "only matched guarded writerless atomic updates can train the reserve" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    trace.begin(101 * ms);
    trace.acceptedAtomic(.position, .{ .sequence = 10, .vblank_ns = 100 * ms, .queried_ns = 102 * ms }, 102 * ms, 103 * ms);
    trace.finish(104 * ms, .gpu);
    trace.presented(11, 116 * ms + 666_667, 117 * ms);
    try std.testing.expectEqual(@as(u64, 3 * ms), trace.adaptive_ready_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.atomic_evidence[1]);
    trace.begin(141 * ms);
    trace.acceptedAtomic(.position, null, 142 * ms, 143 * ms);
    trace.finish(144 * ms, .gpu);
    trace.presented(13, 156 * ms + 666_667, 157 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
    trace.begin(181 * ms);
    trace.acceptedAtomic(.rendered, .{ .sequence = 14, .vblank_ns = 180 * ms, .queried_ns = 182 * ms }, 182 * ms, 183 * ms);
    trace.finish(184 * ms, .gpu);
    trace.presented(15, 196 * ms + 666_667, 197 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
    trace.begin(221 * ms);
    trace.acceptedAtomic(.rendered, .{ .sequence = 16, .vblank_ns = 220 * ms, .queried_ns = 222 * ms }, 222 * ms, 223 * ms);
    trace.fenceExport(223 * ms, 223 * ms + 100, true);
    trace.finish(224 * ms, .gpu);
    trace.fenceObserved(mergeWriterEvidence(.{ .signaled = 225 * ms }, .{ .signaled = 226 * ms }, 221 * ms), 237 * ms, 237 * ms + 100);
    trace.presented(17, 236 * ms + 666_667, 237 * ms);
    try std.testing.expectEqual(@as(u64, 5 * ms), trace.adaptive_ready_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.atomic_evidence[2]);
    trace.begin(261 * ms);
    trace.acceptedAtomic(.position, .{ .sequence = 18, .vblank_ns = 260 * ms, .queried_ns = 262 * ms }, 262 * ms, 263 * ms);
    trace.finish(264 * ms, .gpu);
    trace.presented(20, 293 * ms, 294 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
}

test "causal shadow reserve observes only its actual class and retains confirmed late evidence" {
    const period = 16 * ms;
    var position: Shadow = .{};
    var writer: Shadow = .{};
    position.observe(1, period, true, 0, ms, false);
    writer.observe(1, period, true, 0, 4 * ms, false);
    for (0..120) |_| position.observe(1, period, true, 0, ms, false);
    try std.testing.expectEqual(@as(u64, 7_500_000), position.policy.margin_ns);
    try std.testing.expectEqual(@as(u64, 8_000_000), writer.policy.margin_ns);
    writer.observe(1, period, true, 1, 0, true);
    try std.testing.expectEqual(@as(u64, 1), writer.later);
    try std.testing.expectEqual(@as(u64, 1), writer.unknown);
    try std.testing.expectEqual(@as(u64, 10_000_000), writer.policy.margin_ns);
    try std.testing.expectEqual(@as(u64, 7_500_000), position.policy.margin_ns);
}

test "late guard mask distinguishes missing, future and stale movement and simultaneous failures" {
    var state: GuardState = .{
        .timer = true,
        .started = true,
        .session = true,
        .single_head = true,
        .move_ns = 100 * ms,
        .at_ns = 200 * ms,
        .capture_suspended = false,
        .locked = false,
        .enabled = true,
        .gpu = true,
        .hdr = false,
        .transform = false,
        .bypass = false,
        .cpu_capture = false,
    };
    try std.testing.expectEqual(@as(u16, 0), state.mask());
    state.at_ns += 1;
    try std.testing.expectEqual(@as(u16, 1) << @backingInt(Guard.stale_move), state.mask());
    state.move_ns = 0;
    try std.testing.expectEqual(@as(u16, 1) << @backingInt(Guard.no_move), state.mask());
    state.move_ns = state.at_ns + 1;
    state.timer = false;
    state.cpu_capture = true;
    try std.testing.expectEqual((@as(u16, 1) << @backingInt(Guard.future_move)) |
        (@as(u16, 1) << @backingInt(Guard.timer)) | (@as(u16, 1) << @backingInt(Guard.cpu_capture)), state.mask());
}

test "availability preserves earliest dirty and blocked queue across coalesced publications" {
    var a: Availability = .{};
    a.dirty(30, 10);
    a.publication(30, 20, 25);
    a.dirty(40, 10);
    a.request(40);
    a.dirty(50, 0);
    a.publication(50, 43, 45);
    try std.testing.expectEqual(@as(u64, 30), a.first_dirty_ns);
    try std.testing.expectEqual(@as(u64, 50), a.latest_dirty_ns);
    try std.testing.expectEqual(@as(u64, 20), a.first_repaint_ns);
    try std.testing.expectEqual(@as(u64, 45), a.latest_repaint_ns);
    try std.testing.expectEqual(@as(u64, 10), a.blocked_queue_ns);
    try std.testing.expectEqual(@as(u64, 40), a.first_request_ns);
    var t: Trace = .{ .causal_enabled = true, .availability_enabled = true, .availability = a, .last_completion_ns = 48 };
    t.begin(51);
    t.attachSchedule(.{ .guard_sampled = true, .guard_eligible = true });
    try std.testing.expectEqualDeep(a, t.stages.schedule.availability);
    try std.testing.expectEqual(@as(u64, 48), t.stages.schedule.previous_completion_ns);
    try std.testing.expectEqualDeep(Availability{}, t.availability);
}

test "completed provenance distinguishes published sources from a separate unpublished repaint" {
    var trace = Trace.init(100 * ms, 60_000);
    trace.causal_enabled = true;
    trace.availability_enabled = true;
    trace.origin_enabled = true;
    trace.availability.publication(103 * ms, 101 * ms, 102 * ms);
    trace.availability.origin.note(@backingInt(Origin.Site.shell_deadline), Origin.detailBit(.panel_clock));
    trace.availability.origin.note(@backingInt(Origin.Site.transaction_present), 0);
    var waiting: Origin.Batch = .{};
    waiting.note(@backingInt(Origin.Site.shell_worker), Origin.detailBit(.desktop));
    trace.begin(104 * ms);
    trace.attachSchedule(.{ .guard_sampled = true, .guard_mask = @as(u16, 1) << @backingInt(Guard.no_move), .unpublished_origin = waiting });
    try std.testing.expectEqual(@as(u64, 2), trace.stages.schedule.availability.origin.calls);
    try std.testing.expectEqualDeep(waiting, trace.stages.schedule.unpublished_origin);
    try std.testing.expectEqual(@as(u64, 0), trace.availability.origin.calls);
    trace.accepted(105 * ms);
    trace.finish(106 * ms, .gpu);
    trace.presented(1, 116 * ms, 116 * ms);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_frames);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_mixed);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move_counts[@backingInt(Origin.Site.shell_deadline)]);
    try std.testing.expectEqual(@as(u64, 0), trace.origin_counts[@backingInt(Origin.Site.shell_worker)]);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move_details[@backingInt(Origin.Detail.panel_clock)]);
    try std.testing.expectEqual(@as(u64, 0), trace.origin_conflicts);
    trace.begin(120 * ms);
    trace.attachSchedule(.{ .guard_sampled = true, .guard_eligible = true });
    trace.accepted(121 * ms);
    trace.finish(122 * ms, .gpu);
    trace.presented(2, 133 * ms, 133 * ms);
    try std.testing.expectEqual(@as(u64, 2), trace.origin_frames);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_none);
    try std.testing.expectEqual(@as(u64, 2), trace.origin_calls);
}
