//! Interaction deadlines use monotonic time, independent of projection time.
const std = @import("std");

pub const open_delay_ms: i64 = 400;
pub const close_delay_ms: i32 = 100;
pub const warm_grace_ms: i64 = 300;

pub const Target = struct {
    output_id: usize,
    window_id: u64,

    pub fn matches(self: Target, output_id: ?usize, window_id: ?u64) bool {
        return (output_id == null or self.output_id == output_id.?) and
            (window_id == null or self.window_id == window_id.?);
    }
};

pub const Policy = struct {
    pending: ?Target = null,
    deadline: i64 = 0,
    warm: ?struct { target: Target, until: i64 } = null,

    pub const Action = enum { wait, open };

    pub fn enter(self: *Policy, target: Target, now: i64, active: bool) Action {
        if (active or (if (self.warm) |warm| now < warm.until else false)) {
            self.pending = null;
            return .open;
        }
        if (self.pending) |old| {
            if (old.matches(target.output_id, target.window_id)) return .wait;
        }
        self.pending = target;
        self.deadline = now +| open_delay_ms;
        return .wait;
    }

    pub fn expire(self: *Policy, now: i64) ?Target {
        const target = self.pending orelse return null;
        if (now < self.deadline) return null;
        self.pending = null;
        return target;
    }

    pub fn arm(self: *Policy, now: i64, context: anytype, comptime update: anytype) void {
        if (self.pending == null) return;
        update(context, @as(i32, @intCast(@max(1, self.deadline - now)))) catch self.leave();
    }

    pub fn leave(self: *Policy) void {
        self.pending = null;
    }

    pub fn naturallyDismissed(self: *Policy, target: Target, now: i64) void {
        self.warm = .{ .target = target, .until = now +| warm_grace_ms };
    }

    pub fn invalidateMatching(self: *Policy, output_id: ?usize, window_id: ?u64) void {
        if (self.pending) |target| if (target.matches(output_id, window_id)) self.leave();
        if (self.warm) |warm| {
            if (warm.target.matches(output_id, window_id)) self.warm = null;
        }
    }

    pub fn reset(self: *Policy) void {
        self.* = .{};
    }
};

test "cold hover and repeated motion retain the original deadline" {
    var p: Policy = .{};
    const a: Target = .{ .output_id = 1, .window_id = 2 };
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 0, false));
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 200, false));
    try std.testing.expect(p.expire(399) == null);
    try std.testing.expectEqual(a, p.expire(400).?);
    try std.testing.expect(p.expire(401) == null);
}

test "changing target restarts cold delay and leave cancels it" {
    var p: Policy = .{};
    const a: Target = .{ .output_id = 1, .window_id = 2 };
    const b: Target = .{ .output_id = 2, .window_id = 2 };
    _ = p.enter(a, 0, false);
    _ = p.enter(b, 200, false);
    try std.testing.expect(p.expire(400) == null);
    try std.testing.expectEqual(b, p.expire(600).?);
    _ = p.enter(a, 700, false);
    p.leave();
    try std.testing.expect(p.expire(1200) == null);
}

test "active switching and warm grace are independent of animation" {
    var p: Policy = .{};
    const a: Target = .{ .output_id = 1, .window_id = 2 };
    try std.testing.expectEqual(Policy.Action.open, p.enter(a, 0, true));
    p.naturallyDismissed(a, 100);
    try std.testing.expectEqual(Policy.Action.open, p.enter(a, 399, false));
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 400, false));
    p.reset();
    try std.testing.expect(p.expire(900) == null);
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 900, false));
}

test "explicit reset clears warm grace" {
    var p: Policy = .{};
    const a: Target = .{ .output_id = 1, .window_id = 2 };
    p.naturallyDismissed(a, 100);
    p.reset();
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 101, false));
}

test "an expired request establishes no warmth without natural dismissal" {
    var policy: Policy = .{};
    const target: Target = .{ .output_id = 1, .window_id = 2 };
    _ = policy.enter(target, 0, false);
    try std.testing.expectEqual(target, policy.expire(400).?);
    try std.testing.expectEqual(Policy.Action.wait, policy.enter(target, 401, false));
}

test "a replacement output or window cannot satisfy the old request" {
    var policy: Policy = .{};
    const target: Target = .{ .output_id = 1, .window_id = 2 };
    _ = policy.enter(target, 0, false);
    policy.invalidateMatching(3, target.window_id);
    const expired = policy.expire(400).?;
    try std.testing.expect(!expired.matches(3, target.window_id));
    try std.testing.expect(!expired.matches(target.output_id, 3));

    policy.naturallyDismissed(target, 400);
    policy.invalidateMatching(target.output_id, null);
    try std.testing.expectEqual(Policy.Action.wait, policy.enter(target, 401, false));
    policy.invalidateMatching(null, target.window_id);
    try std.testing.expect(policy.expire(900) == null);
}

test "timer failure drops the request and the next entry waits again" {
    const Timer = struct {
        fn update(delay_ms: *i32, delay: i32) !void {
            delay_ms.* = delay;
            return error.TimerUnavailable;
        }
    };
    var policy: Policy = .{};
    const target: Target = .{ .output_id = 1, .window_id = 2 };
    _ = policy.enter(target, 0, false);
    var delay_ms: i32 = 0;
    policy.arm(100, &delay_ms, Timer.update);
    try std.testing.expectEqual(300, delay_ms);
    try std.testing.expect(policy.expire(400) == null);
    try std.testing.expectEqual(Policy.Action.wait, policy.enter(target, 500, false));
    try std.testing.expect(policy.expire(899) == null);
    try std.testing.expectEqual(target, policy.expire(900).?);
}
