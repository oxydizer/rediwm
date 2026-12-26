//! Page-flip observations, clock validation and deadline accounting.

const timing = @import("native_kms_timing.zig");
const Trace = timing.Trace;
const tolerance = timing.tolerance;
const Guard = timing.Guard;
const Pending = timing.Pending;

pub fn classifyFence(self: *Trace, submitted: Pending, kernel_ns: u64, callback_ns: u64, late: i32) void {
    switch (submitted.stages.fence) {
        .not_requested, .export_failed => {},
        .pending, .query_failed => self.fence_query_failures +|= 1,
        .active => self.fence_active +|= 1,
        .failed => self.fence_errors +|= 1,
        .untimed => self.fence_untimed +|= 1,
        .signaled => |timestamp| {
            // A reservation may contain an old or already-completed
            // fence after a synchronous render. Do not assign that old
            // timestamp to the current GPU submission.
            if (submitted.begin_ns == 0 or kernel_ns == 0 or callback_ns == 0 or
                timestamp < submitted.begin_ns or timestamp > kernel_ns +| tolerance or timestamp > callback_ns +| tolerance)
            {
                self.fence_stale +|= 1;
                return;
            }
            self.fence_completion_wall.add(timestamp - submitted.begin_ns);
            if (submitted.queue_ns != 0 and timestamp <= submitted.queue_ns) self.fence_before_queue +|= 1;
            if (submitted.target == null or submitted.stages.vblank_ns == 0) return;
            const deadline = submitted.stages.vblank_ns +| self.period_ns;
            if (timestamp <= deadline -| tolerance) {
                self.fence_early +|= 1;
                if (late == 0 and submitted.finish_ns >= submitted.begin_ns)
                    self.adaptive_ready_ns = @max(timestamp - submitted.begin_ns, submitted.finish_ns - submitted.begin_ns);
                if (late > 0) self.fence_early_late +|= 1;
            } else if (timestamp > deadline +| tolerance) {
                self.fence_after +|= 1;
                if (late > 0) self.fence_after_late +|= 1;
            } else {
                self.fence_near +|= 1;
                if (late > 0) self.fence_near_late +|= 1;
            }
        },
    }
}

fn recordGuardsAndOrigin(self: *Trace, sched: timing.Schedule, kernel_ns: u64, callback_ns: u64) void {
    if (self.availability_enabled and sched.guard_sampled) {
        self.causal_guard_complete += 1;
        if (sched.guard_eligible != (sched.guard_mask == 0)) self.causal_guard_conflicts += 1;
        if (sched.guard_mask != 0) self.causal_guard_inactive += 1;
        for (&self.causal_guard_counts, 0..) |*count, index| if (sched.guard_mask & (@as(u16, 1) << @as(u4, @intCast(index))) != 0) {
            count.* += 1;
        };
    }
    if (self.origin_enabled) {
        const avail = sched.availability;
        const batch = avail.origin;
        const no_move = sched.guard_sampled and sched.guard_mask == @as(u16, 1) << @as(u4, @backingInt(Guard.no_move));
        self.origin_frames += 1;
        if (no_move) self.origin_no_move += 1;
        if (no_move and batch.calls == 0) self.origin_no_move_none += 1;
        if (batch.calls == 0) self.origin_none += 1;
        if (@popCount(batch.mask) > 1) self.origin_mixed += 1;
        self.origin_calls +|= batch.calls;
        if ((batch.calls != 0) != (avail.first_repaint_ns != 0) or
            (batch.calls == 0) != (batch.mask == 0) or
            (batch.calls != 0 and (batch.mask & (@as(u64, 1) << @backingInt(batch.first)) == 0 or
                batch.mask & (@as(u64, 1) << @backingInt(batch.latest)) == 0)))
            self.origin_conflicts += 1;
        for (&self.origin_counts, 0..) |*value, index| {
            if (batch.mask & (@as(u64, 1) << @as(u6, @intCast(index))) != 0) {
                value.* += 1;
                if (no_move) self.origin_no_move_counts[index] += 1;
            }
        }
        for (&self.origin_details, 0..) |*value, index| {
            if (batch.detail & (@as(u32, 1) << @as(u5, @intCast(index))) != 0) {
                value.* += 1;
                if (no_move) self.origin_no_move_details[index] += 1;
            }
        }
    }
    if (self.availability_enabled) {
        if (sched.availability.blocked_queue_ns != 0) self.causal_guard_blocked += 1;
        self.last_completion_ns = callback_ns;
        self.last_vblank_ns = kernel_ns;
    }
}

fn recordTarget(self: *Trace, submitted: Pending, sequence: u64) i32 {
    var late: i32 = 0;
    if (submitted.target) |target| {
        const capture = submitted.stages.capture_requested or submitted.stages.capture_staged;
        const offscreen = if (submitted.stages.publication) |pub_info| pub_info.offscreen else false;
        if (capture) self.capture_targets +|= 1;
        if (offscreen) self.offscreen_targets +|= 1;
        // Page flip events expose a 32-bit sequence. Compare modulo
        // that width, including wrap from 0xffffffff to zero.
        const delta: i32 = @bitCast(@as(u32, @truncate(sequence)) -% target);
        late = delta;
        if (delta == 0) {
            self.target_matched +|= 1;
        } else if (delta > 0) {
            self.target_later +|= 1;
            if (capture) self.capture_late_targets +|= 1;
            if (offscreen) self.offscreen_late_targets +|= 1;
            self.target_max_late = @max(self.target_max_late, @as(u64, @intCast(delta)));
        } else {
            self.target_earlier +|= 1;
        }
    }
    return late;
}

pub fn presented(self: *Trace, sequence: u64, kernel_ns: u64, callback_ns: u64) void {
    const submitted = self.pending orelse return;
    self.pending = null;
    self.completed +|= 1;
    self.adaptive_ready_ns = 0;
    const late = recordTarget(self, submitted, sequence);
    const old_near = self.fence_near;
    const old_near_late = self.fence_near_late;
    const old_risks = if (self.causal_enabled) self.fence_near +| self.fence_after +| self.fence_active +| self.fence_errors else 0;
    if (self.fence_enabled) self.classifyFence(submitted, kernel_ns, callback_ns, late);
    const queue_known = submitted.queue_ns != 0 and kernel_ns != 0;
    const callback_known = callback_ns != 0 and kernel_ns != 0;
    const queue_valid = queue_known and kernel_ns >= submitted.queue_ns;
    const callback_valid = callback_known and callback_ns >= kernel_ns;
    const valid = queue_valid and callback_valid;
    const long_wait = queue_valid and self.period_ns != 0 and kernel_ns - submitted.queue_ns > self.period_ns +| tolerance;
    if (self.target_enabled and (late != 0 or long_wait)) {
        self.outlier_count +|= 1;
        if (self.outlier_kept < self.outliers.len) {
            self.outliers[self.outlier_kept] = .{
                .pending = submitted,
                .sequence = sequence,
                .kernel_ns = kernel_ns,
                .callback_ns = callback_ns,
                .late = late,
                .long_wait = long_wait,
            };
            self.outlier_kept += 1;
        }
    }
    // A DRM vblank timestamp can slightly lead delivery of its event
    // (observed on physical Renoir). Preserve that signed discrepancy.
    // Accept only an explicitly bounded lead for guarded nominal-period
    // estimates, not for a nonnegative dispatch-latency measurement.
    const near_future = callback_known and callback_ns < kernel_ns and kernel_ns - callback_ns <= tolerance;
    const deadline_clock = queue_valid and (callback_valid or near_future) and
        submitted.begin_ns != 0 and submitted.queue_ns >= submitted.begin_ns and callback_ns >= submitted.queue_ns;
    if (submitted.stages.atomic != .legacy) {
        const kind = @backingInt(submitted.stages.atomic);
        self.atomic_completed[kind] += 1;
        // Position-only commits change no framebuffer contents. Their
        // whole CPU submission is the cost, but only a matched, guarded
        // target with a valid clock qualifies. Rendered/demotion frames
        // still require fresh writer-fence evidence.
        if (submitted.stages.atomic == .position and self.fence_enabled and
            submitted.target != null and late == 0 and deadline_clock and
            submitted.finish_ns >= submitted.begin_ns and submitted.finish_ns <= kernel_ns)
            self.adaptive_ready_ns = @max(1, submitted.finish_ns - submitted.begin_ns);
        if (!deadline_clock) self.adaptive_ready_ns = 0;
        if (self.adaptive_ready_ns != 0) self.atomic_evidence[kind] += 1;
    }
    if (self.causal_enabled) {
        const sched = submitted.stages.schedule;
        recordGuardsAndOrigin(self, sched, kernel_ns, callback_ns);
        const class: usize = if (submitted.stages.atomic == .position) 0 else 1;
        self.causal_reasons[@backingInt(sched.reason)] += 1;
        if (sched.position_candidate) {
            self.causal_candidates += 1;
            if (class == 1) self.causal_candidate_writers += 1;
        }
        if (sched.due_ns != 0 and sched.fire_ns >= sched.due_ns)
            self.causal_timer_late.add(sched.fire_ns - sched.due_ns);
        const cost = if (deadline_clock) self.adaptive_ready_ns else 0;
        const shadow = &self.shadow[class];
        shadow.observe(self.started_ns, self.period_ns, submitted.target != null, late, cost, self.fence_near +| self.fence_after +| self.fence_active +| self.fence_errors != old_risks or long_wait);
        if (submitted.target != null and submitted.stages.vblank_ns != 0) {
            const nominal = submitted.stages.vblank_ns +| self.period_ns;
            const margin = nominal -| submitted.stages.ioctl_return_ns;
            shadow.margin_min_ns = @min(shadow.margin_min_ns, margin);
            if (margin < shadow.policy.readiness_slack_ns) shadow.margin_under_guard += 1;
            // Use the same freshness and deadline checks as the actual
            // fence classification, not a second interpretation.
            shadow.signal_near += self.fence_near - old_near;
            shadow.signal_near_late += self.fence_near_late - old_near_late;
        }
    }
    // Validate each interval separately. A kernel timestamp preceding
    // submission may still give a usable callback-lag measurement.
    if (queue_valid) {
        const wait = kernel_ns - submitted.queue_ns;
        self.queue_wait.add(wait);
        if (long_wait) self.long_queue_waits +|= 1;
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
