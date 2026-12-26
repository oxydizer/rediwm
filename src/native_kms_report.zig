//! Print the KMS timing report without mutating the trace.

const std = @import("std");
const Origin = @import("native_repaint_origin.zig");
const ms = std.time.ns_per_ms;
const timing = @import("native_kms_timing.zig");
const Trace = timing.Trace;
const ScheduleReason = timing.ScheduleReason;
const Guard = timing.Guard;

fn elapsedUs(start_ns: u64, end_ns: u64) u64 {
    return if (start_ns != 0 and end_ns >= start_ns) (end_ns - start_ns) / 1000 else 0;
}

pub fn report(self: *const Trace, head: u32, connector: u32, end_ns: u64) void {
    std.debug.print("clint-kms head={d} connector={d} refresh_mhz={d} elapsed_ms={d} publishes={d} coalesced={d} requests={d} attempts={d} kept={d} modesets={d} failed={d} queued={d} completed={d} abandoned={d} gpu={d} bypass={d} software={d} sequence_gaps={d} early_attempt_gaps={d} early_queue_gaps={d} long_queue_waits={d} invalid_clock={d} invalid_submit={d} missing_clock={d} kernel_before_queue={d} queue_ahead_max_us={d} kernel_after_callback={d} kernel_ahead_max_us={d}\n", .{
        head, connector, self.refresh_mhz, (end_ns -| self.started_ns) / ms, self.publishes, self.coalesced, self.requests, self.attempts, self.kept, self.modesets, self.failed, self.queued, self.completed, self.abandoned, self.gpu, self.bypass, self.software, self.sequence_gaps, self.early_attempt_gaps, self.early_queue_gaps, self.long_queue_waits, self.invalid_clock, self.invalid_submit, self.missing_clock, self.kernel_before_queue, self.queue_ahead_max_ns / 1000, self.kernel_after_callback, self.kernel_ahead_max_ns / 1000,
    });
    std.debug.print("clint-kms-deadlines head={d} connector={d} sequence_pairs={d} nonincreasing_sequences={d} deadline_pairs={d} near_future_pairs={d} unclassified_pairs={d} unclassified_gaps={d} early_attempt_pairs={d} early_queue_pairs={d} dispatch_ahead_samples={d} dispatch_ahead_mean_us={d} dispatch_ahead_max_us={d}\n", .{
        head, connector, self.sequence_pairs, self.nonincreasing_sequences, self.deadline_pairs, self.near_future_pairs, self.sequence_pairs -| self.deadline_pairs, self.unclassified_gaps, self.early_attempt_pairs, self.early_queue_pairs, self.dispatch_ahead.count, self.dispatch_ahead.meanUs(), self.dispatch_ahead.max_ns / 1000,
    });
    if (self.target_enabled) std.debug.print("clint-kms-target head={d} connector={d} queries={d} query_failed={d} query_samples={d} query_mean_us={d} query_max_us={d} guard_rejected={d} eligible={d} unclassified={d} matched={d} later={d} earlier={d} abandoned={d} max_late_sequences={d}\n", .{
        head, connector, self.target_queries, self.target_query_failed, self.target_query_wall.count, self.target_query_wall.meanUs(), self.target_query_wall.max_ns / 1000, self.target_guard_rejected, self.target_eligible, self.queued -| self.target_eligible, self.target_matched, self.target_later, self.target_earlier, self.target_abandoned, self.target_max_late,
    });
    if (self.atomic_completed[1] + self.atomic_completed[2] + self.atomic_completed[3] != 0)
        std.debug.print("clint-kms-atomic head={d} connector={d} position={d} rendered={d} demote={d} position_evidence={d} rendered_evidence={d} demote_evidence={d}\n", .{
            head,                    connector,               self.atomic_completed[1], self.atomic_completed[2], self.atomic_completed[3],
            self.atomic_evidence[1], self.atomic_evidence[2], self.atomic_evidence[3],
        });
    if (self.fence_enabled) std.debug.print("clint-kms-fence head={d} connector={d} attempts={d} export_failed={d} query_failed={d} active={d} errors={d} untimed={d} stale={d} abandoned={d} timed={d} before_queue={d} early={d} early_late={d} near={d} near_late={d} after={d} after_late={d} export_mean_us={d} export_max_us={d} query_mean_us={d} query_max_us={d} ready_mean_us={d} ready_p95_upper_us={d} ready_max_us={d}\n", .{
        head, connector, self.fence_attempts, self.fence_export_failures, self.fence_query_failures, self.fence_active, self.fence_errors, self.fence_untimed, self.fence_stale, self.fence_abandoned, self.fence_completion_wall.count, self.fence_before_queue, self.fence_early, self.fence_early_late, self.fence_near, self.fence_near_late, self.fence_after, self.fence_after_late, self.fence_export_wall.meanUs(), self.fence_export_wall.max_ns / 1000, self.fence_query_wall.meanUs(), self.fence_query_wall.max_ns / 1000, self.fence_completion_wall.meanUs(), self.fence_completion_wall.p95UpperUs(), self.fence_completion_wall.max_ns / 1000,
    });
    if (self.causal_enabled) {
        for (self.shadow, [_][]const u8{ "position", "writer" }) |state, name| {
            std.debug.print("clint-causal-shadow class={s} completed={d} classified={d} matched={d} later={d} earlier={d} unknown={d} risks={d} healthy={d} widened={d} tightened={d} min_us={d} max_us={d} final_us={d} ready_samples={d} ready_p95_upper_us={d} ready_max_us={d} margin_min_us={d} margin_under_guard={d} signal_near={d} signal_near_late={d}\n", .{
                name, state.completed, state.classified, state.matched, state.later, state.earlier, state.unknown, state.risks, state.policy.healthy, state.policy.widened, state.policy.tightened, state.policy.min_ns / 1000, state.policy.max_ns / 1000, state.policy.margin_ns / 1000, state.ready.count, state.ready.p95UpperUs(), state.ready.max_ns / 1000, if (state.margin_min_ns == std.math.maxInt(u64)) 0 else state.margin_min_ns / 1000, state.margin_under_guard, state.signal_near, state.signal_near_late,
            });
        }
        for (self.causal_reasons, 0..) |count, i|
            std.debug.print("clint-causal-reason reason={s} completed={d}\n", .{ @tagName(@as(ScheduleReason, @fromBackingInt(@intCast(i)))), count });
        if (self.availability_enabled) {
            std.debug.print("clint-guard-coverage sampled={d} inactive={d} blocked={d} conflicts={d}\n", .{ self.causal_guard_complete, self.causal_guard_inactive, self.causal_guard_blocked, self.causal_guard_conflicts });
            for (self.causal_guard_counts, 0..) |count, index|
                std.debug.print("clint-guard-count guard={s} completed={d}\n", .{ @tagName(@as(Guard, @fromBackingInt(@intCast(index)))), count });
        }
        if (self.origin_enabled) {
            std.debug.print("clint-origin-coverage sampled={d} none={d} mixed={d} calls={d} conflicts={d} no_move_only={d} no_move_none={d}\n", .{
                self.origin_frames, self.origin_none, self.origin_mixed, self.origin_calls, self.origin_conflicts, self.origin_no_move, self.origin_no_move_none,
            });
            for (self.origin_counts, 0..) |value, index| std.debug.print("clint-origin-count id={d} site={s} completed={d} no_move_only={d}\n", .{ index, @tagName(@as(Origin.Site, @fromBackingInt(@intCast(index)))), value, self.origin_no_move_counts[index] });
            for (self.origin_details, 0..) |value, index| std.debug.print("clint-origin-detail id={d} detail={s} completed={d} no_move_only={d}\n", .{ index, @tagName(@as(Origin.Detail, @fromBackingInt(@intCast(index)))), value, self.origin_no_move_details[index] });
        }
        std.debug.print("clint-causal-coverage candidates={d} candidate_writers={d} timer_late_samples={d} timer_late_max_us={d}\n", .{
            self.causal_candidates, self.causal_candidate_writers, self.causal_timer_late.count, self.causal_timer_late.max_ns / 1000,
        });
    }
    if (self.target_enabled) {
        std.debug.print("clint-kms-outliers head={d} connector={d} capture_targets={d} capture_late={d} offscreen_targets={d} offscreen_late={d} outliers={d} retained={d} omitted={d} capture_stage_samples={d} capture_stage_mean_us={d} capture_stage_p95_upper_us={d} capture_stage_max_us={d}\n", .{
            head, connector, self.capture_targets, self.capture_late_targets, self.offscreen_targets, self.offscreen_late_targets, self.outlier_count, self.outlier_kept, self.outlier_count -| @as(u64, @intCast(self.outlier_kept)), self.capture_stage_wall.count, self.capture_stage_wall.meanUs(), self.capture_stage_wall.p95UpperUs(), self.capture_stage_wall.max_ns / 1000,
        });
        for (self.outliers[0..self.outlier_kept]) |event| {
            const frame = event.pending;
            const stage = frame.stages;
            const pub_info = stage.publication;
            const expected = frame.target orelse 0;
            std.debug.print("clint-kms-outlier head={d} connector={d} seq={d} target_known={d} expected={d} delta={d} long_wait={d} capture_requested={d} capture_staged={d} scene_known={d} offscreen={d} scene_us={d} publish_age_us={d} prequeue_us={d} gpu_render_us={d} ioctl_us={d} capture_submit_us={d} submit_us={d} margin_us={d} queue_us={d} callback_lag_us={d} callback_ahead_us={d}\n", .{
                head, connector, event.sequence, @intFromBool(frame.target != null), expected, event.late, @intFromBool(event.long_wait), @intFromBool(stage.capture_requested), @intFromBool(stage.capture_staged), @intFromBool(pub_info != null), @intFromBool(if (pub_info) |p| p.offscreen else false), if (pub_info) |p| p.render_ns / 1000 else 0, if (pub_info) |p| elapsedUs(p.at_ns, frame.begin_ns) else 0, elapsedUs(frame.begin_ns, frame.queue_ns), stage.gpu_render_ns / 1000, elapsedUs(frame.queue_ns, stage.ioctl_return_ns), stage.capture_submit_ns / 1000, elapsedUs(frame.begin_ns, frame.finish_ns), if (frame.target != null) elapsedUs(stage.ioctl_return_ns, stage.vblank_ns +| self.period_ns) else 0, elapsedUs(frame.queue_ns, event.kernel_ns), elapsedUs(event.kernel_ns, event.callback_ns), elapsedUs(event.callback_ns, event.kernel_ns),
            });
            if (self.causal_enabled) {
                const sched = stage.schedule;
                std.debug.print("clint-causal-outlier seq={d} class={s} reason={s} candidate={d} decision_ns={d} move_ns={d} last_vblank_ns={d} arm_ns={d} due_ns={d} fire_ns={d} deferred_ns={d} prior_due_ns={d} prior_fire_ns={d} dispatch_ns={d} begin_ns={d} queue_ns={d} return_ns={d} pub_ns={d} margin_requested_ns={d} nominal_ns={d} signal_ns={d} kernel_ns={d}\n", .{
                    event.sequence, @tagName(stage.atomic), @tagName(sched.reason), @intFromBool(sched.position_candidate), sched.decision_ns, sched.move_ns, sched.last_vblank_ns, sched.arm_ns, sched.due_ns, sched.fire_ns, sched.deferred_ns, sched.prior_due_ns, sched.prior_fire_ns, sched.dispatch_ns, frame.begin_ns, frame.queue_ns, stage.ioctl_return_ns, if (pub_info) |p| p.at_ns else 0, sched.requested_margin_ns, if (frame.target != null) stage.vblank_ns +| self.period_ns else 0, if (stage.fence == .signaled) stage.fence.signaled else 0, event.kernel_ns,
                });
            }
            if (self.availability_enabled) {
                const sched = stage.schedule;
                const avail = sched.availability;
                std.debug.print("clint-guard-outlier seq={d} sampled={d} eligible={d} mask={d} guard_ns={d} move_request_ns={d} move_received_ns={d} first_dirty_ns={d} latest_dirty_ns={d} first_pub_ns={d} latest_pub_ns={d} first_repaint_ns={d} latest_repaint_ns={d} first_transaction_ns={d} latest_transaction_ns={d} first_request_ns={d} latest_request_ns={d} unpublished_repaint_ns={d} blocked_queue_ns={d} previous_completion_ns={d} previous_release_ns={d} previous_callback_done_ns={d} previous_vblank_ns={d}\n", .{
                    event.sequence,                  @intFromBool(sched.guard_sampled), @intFromBool(sched.guard_eligible), sched.guard_mask,             sched.guard_ns,         sched.latest_move_request_ns, sched.latest_move_received_ns,
                    avail.first_dirty_ns,            avail.latest_dirty_ns,             avail.first_publication_ns,         avail.latest_publication_ns,  avail.first_repaint_ns, avail.latest_repaint_ns,      avail.first_transaction_ns,
                    avail.latest_transaction_ns,     avail.first_request_ns,            avail.latest_request_ns,            sched.unpublished_repaint_ns, avail.blocked_queue_ns, sched.previous_completion_ns, sched.previous_release_ns,
                    sched.previous_callback_done_ns, sched.previous_vblank_ns,
                });
            }
            if (self.origin_enabled) {
                const batch = stage.schedule.availability.origin;
                const waiting = stage.schedule.unpublished_origin;
                std.debug.print("clint-origin-outlier seq={d} calls={d} mask={d} first={s} latest={s} detail={d} unpublished_calls={d} unpublished_mask={d} unpublished_first={s} unpublished_latest={s} unpublished_detail={d}\n", .{
                    event.sequence, batch.calls,  batch.mask,              @tagName(batch.first),    @tagName(batch.latest), batch.detail,
                    waiting.calls,  waiting.mask, @tagName(waiting.first), @tagName(waiting.latest), waiting.detail,
                });
            }
            if (self.fence_enabled) std.debug.print("clint-kms-fence-outlier head={d} connector={d} seq={d} status={s} signal_ns={d} begin_ns={d} nominal_deadline_ns={d} kernel_ns={d}\n", .{
                head, connector, event.sequence, @tagName(stage.fence), if (stage.fence == .signaled) stage.fence.signaled else 0, frame.begin_ns, if (frame.target != null) stage.vblank_ns +| self.period_ns else 0, event.kernel_ns,
            });
        }
    }
    std.debug.print("clint-kms-latency head={d} connector={d} submit_samples={d} submit_mean_us={d} submit_p95_upper_us={d} submit_max_us={d} primary_samples={d} primary_mean_us={d} primary_p95_upper_us={d} primary_max_us={d} queue_samples={d} queue_mean_us={d} queue_p95_upper_us={d} queue_max_us={d} dispatch_samples={d} dispatch_mean_us={d} dispatch_p95_upper_us={d} dispatch_max_us={d}\n", .{
        head, connector, self.submit_wall.count, self.submit_wall.meanUs(), self.submit_wall.p95UpperUs(), self.submit_wall.max_ns / 1000, self.primary_wall.count, self.primary_wall.meanUs(), self.primary_wall.p95UpperUs(), self.primary_wall.max_ns / 1000, self.queue_wait.count, self.queue_wait.meanUs(), self.queue_wait.p95UpperUs(), self.queue_wait.max_ns / 1000, self.dispatch_lag.count, self.dispatch_lag.meanUs(), self.dispatch_lag.p95UpperUs(), self.dispatch_lag.max_ns / 1000,
    });
}
