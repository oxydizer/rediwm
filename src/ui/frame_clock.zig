//! One clock per output. The host owns scheduling, timers and damage.
const std = @import("std");
const anim = @import("anim.zig");

pub const Clock = struct {
    last_ms: i64 = 0,

    /// An expired target falls back to frame start. Leave the scheduler's
    /// original target intact for miss accounting.
    pub fn frame(self: *Clock, start_ns: u64, target_ns: ?u64, pinned_ms: ?i64) Frame {
        if (pinned_ms) |ms| return .{ .ms = ms };
        const ms: i64 = @intCast(@max(start_ns, target_ns orelse start_ns) / std.time.ns_per_ms);
        self.last_ms = @max(self.last_ms, ms);
        return .{ .ms = self.last_ms };
    }

    /// A synchronous repaint can occur before the previous planned sample.
    pub fn sampleTime(self: Clock, now_ms: i64) i64 {
        return if (anim.clockOverridden()) now_ms else @max(self.last_ms, now_ms);
    }

    /// Continue from the latest visual state, but start the new curve at
    /// the actual input time. Never delay input until a predicted vblank.
    pub fn retarget(self: Clock, curve: *anim.Anim, now_ms: i64, to: f32, spec: anim.Curve) void {
        const at = self.sampleTime(now_ms);
        if (at == now_ms) return curve.retargetTo(now_ms, to, spec);
        if (curve.to == to and curve.active()) return;
        curve.continueFrom(now_ms, curve.value(at), to, curve.velocity(at), spec);
    }
};

pub const Frame = struct {
    ms: i64,
    needs_next: bool = false,

    /// Only finite transitions may extend the frame stream. Paint-only
    /// effects can read ms when their region is already being repainted.
    pub fn transition(self: *Frame, curve: *anim.Anim, quantum: f32) bool {
        const changed = curve.sampleChanged(self.ms, quantum);
        if (!curve.settled(self.ms)) self.needs_next = true;
        return changed;
    }
};

test "mixed outputs, missed targets, unplanned frames and overrides" {
    var a: Clock = .{};
    var b: Clock = .{};
    const ms = std.time.ns_per_ms;
    try std.testing.expectEqual(117, a.frame(115 * ms, 117 * ms, null).ms);
    try std.testing.expectEqual(108, b.frame(107 * ms, 108 * ms, null).ms);
    try std.testing.expectEqual(117, a.frame(116 * ms, null, null).ms);
    try std.testing.expectEqual(140, a.frame(140 * ms, 132 * ms, null).ms);
    try std.testing.expectEqual(0, a.frame(141 * ms, null, 0).ms);
    try std.testing.expectEqual(175, a.frame(175 * ms, null, null).ms);
}

test "unchanged pixel can need another frame, final pixel paints once" {
    var curve = anim.Anim.initDuration(0, 1, 0, 100, .out_cubic);
    var first: Frame = .{ .ms = 85 };
    _ = first.transition(&curve, 1);
    var tail: Frame = .{ .ms = 90 };
    try std.testing.expect(!tail.transition(&curve, 1));
    try std.testing.expect(tail.needs_next);
    var end: Frame = .{ .ms = 230 };
    try std.testing.expect(end.transition(&curve, 1));
    try std.testing.expect(!end.needs_next);
    try std.testing.expectEqual(@as(f32, 1), curve.value(end.ms));
    var idle: Frame = .{ .ms = 300 };
    try std.testing.expect(!idle.transition(&curve, 0.5));
    try std.testing.expect(!idle.needs_next);
}

test "interrupt a planned hover before presentation without rewinding or deferring input" {
    const ms = std.time.ns_per_ms;
    var clock: Clock = .{};
    var hover = anim.Anim.initDuration(0, 1, 0, 100, .out_cubic);
    var planned = clock.frame(30 * ms, 40 * ms, null);
    const shown = hover.value(planned.ms);
    try std.testing.expect(planned.transition(&hover, 0.01));
    clock.retarget(&hover, 32, 0, .{ .duration = .{ .ms = 100, .ease = .out_cubic } });
    try std.testing.expectEqual(32, hover.start_ms);
    try std.testing.expectEqual(shown, hover.from);
    var next = clock.frame(45 * ms, 42 * ms, null);
    try std.testing.expectEqual(45, next.ms);
    try std.testing.expect(hover.value(next.ms) < shown);
    try std.testing.expect(next.transition(&hover, 0.01));
    var same = clock.frame(45 * ms, null, null);
    try std.testing.expect(!same.transition(&hover, 0.01));
    try std.testing.expect(same.needs_next);
    var end = clock.frame(132 * ms, null, null);
    try std.testing.expect(end.transition(&hover, 0.01));
    try std.testing.expect(!end.needs_next);
}
