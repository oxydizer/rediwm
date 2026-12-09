//! Interaction deadlines use monotonic time, independent of projection time.
const std = @import("std");

pub const open_delay_ms: i64 = 400;
pub const close_delay_ms: i32 = 100;
pub const warm_grace_ms: i64 = 300;

pub const Target = struct {
    output_id: usize,
    window_id: u64,
};

pub const Policy = struct {
    pending: ?Target = null,
    deadline: i64 = 0,
    warm_until: ?i64 = null,

    pub const Action = enum { wait, open };

    pub fn enter(self: *Policy, target: Target, now: i64, active: bool) Action {
        if (active or (if (self.warm_until) |until| now < until else false)) {
            self.pending = null;
            return .open;
        }
        if (self.pending) |old| {
            if (std.meta.eql(old, target)) return .wait;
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

    pub fn leave(self: *Policy) void {
        self.pending = null;
    }

    pub fn naturallyDismissed(self: *Policy, now: i64) void {
        self.warm_until = now +| warm_grace_ms;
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
    p.naturallyDismissed(100);
    try std.testing.expectEqual(Policy.Action.open, p.enter(a, 399, false));
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 400, false));
    p.reset();
    try std.testing.expect(p.expire(900) == null);
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 900, false));
}

test "explicit reset clears warm grace" {
    var p: Policy = .{};
    const a: Target = .{ .output_id = 1, .window_id = 2 };
    p.naturallyDismissed(100);
    p.reset();
    try std.testing.expectEqual(Policy.Action.wait, p.enter(a, 101, false));
}
