//! Pure session admission policy. No transport or physical-event inference.
const std = @import("std");

pub const Gate = struct {
    enabled: bool = false,
    ready: bool = false,
    active: bool = false,
    unlocked: bool = false,
    linux: bool = false,

    pub fn open(self: Gate) bool {
        return self.enabled and self.ready and self.active and self.unlocked and self.linux;
    }
};

pub const Evidence = struct {
    provider: u64,
    object: u64,
    // Issued only by a verified physical insertion source, never a snapshot diff.
    insertion: u64,
};

pub const Policy = struct {
    gate: Gate = .{},
    provider: u64 = 0,
    // Monotonic event watermark from the session's physical event source.
    watermark: u64 = 0,
    epoch: u64 = 1,

    pub fn baseline(self: *Policy, gate: Gate, provider: u64, watermark: u64) void {
        self.gate = gate;
        self.provider = provider;
        self.watermark = @max(self.watermark, watermark);
        self.epoch +|= 1;
    }

    // Consume before attempting submission, including failed eligibility.
    // Caller must deliver ordered events, one per filesystem, with unique
    // insertion sequence numbers. A reconnect must have fresh evidence.
    pub fn admit(self: *Policy, evidence: Evidence, eligible: bool) ?u64 {
        if (evidence.insertion == 0 or evidence.insertion <= self.watermark) return null;
        self.watermark = evidence.insertion;
        if (!self.gate.open() or self.epoch == std.math.maxInt(u64) or
            self.provider == 0 or evidence.provider != self.provider or
            evidence.object == 0 or !eligible) return null;
        return self.epoch;
    }

    pub fn current(self: *const Policy, epoch: u64, provider: u64) bool {
        return self.gate.open() and epoch != std.math.maxInt(u64) and
            epoch == self.epoch and provider != 0 and provider == self.provider;
    }
};

test "automount baseline and revocation consume old insertion opportunities" {
    const gate: Gate = .{ .enabled = true, .ready = true, .active = true, .unlocked = true, .linux = true };
    var policy: Policy = .{};
    policy.baseline(gate, 1, 10);
    try std.testing.expect(policy.admit(.{ .provider = 1, .object = 2, .insertion = 10 }, true) == null);
    const epoch = policy.admit(.{ .provider = 1, .object = 2, .insertion = 11 }, true).?;
    try std.testing.expect(policy.current(epoch, 1));
    try std.testing.expect(policy.admit(.{ .provider = 1, .object = 2, .insertion = 11 }, true) == null);
    var locked = gate;
    locked.unlocked = false;
    policy.baseline(locked, 1, 11);
    try std.testing.expect(!policy.current(epoch, 1));
    try std.testing.expect(policy.admit(.{ .provider = 1, .object = 3, .insertion = 12 }, true) == null);
    policy.baseline(gate, 2, 12);
    try std.testing.expect(policy.admit(.{ .provider = 2, .object = 3, .insertion = 12 }, true) == null);
    try std.testing.expect(policy.admit(.{ .provider = 1, .object = 4, .insertion = 13 }, true) == null);
    try std.testing.expect(policy.admit(.{ .provider = 2, .object = 4, .insertion = 14 }, false) == null);
    try std.testing.expect(policy.admit(.{ .provider = 2, .object = 4, .insertion = 14 }, true) == null);
    try std.testing.expect(policy.admit(.{ .provider = 2, .object = 5, .insertion = 15 }, true) != null);
}
