//! Pure, fail-closed startup qualification. The noninstalled vault fixture
//! does not call this with a production-ready service. No bus or process I/O.
const std = @import("std");
const policy = @import("provider_policy.zig");

pub const Session = enum { normal_desktop, greeter, nested, headless, unknown };
pub const Settings = struct {
    enabled: bool = policy.default_enabled,
    session: Session = .unknown,
    qualified_provider_installed: bool = false,
};
pub const Ticket = struct { generation: u64 };
pub const ClaimReply = enum { primary_owner, existing_owner, queued, already_owner, unavailable };
pub const Phase = enum { idle, probing, rechecking, may_claim, claiming, owned, retired };

pub const Gate = struct {
    generation: u64 = 0,
    phase: Phase = .idle,

    /// Invalidate the previous attempt before considering the new settings.
    /// A configuration toggle or bus loss may never reuse an old reply.
    pub fn begin(self: *Gate, settings: Settings) ?Ticket {
        self.phase = .retired;
        if (self.generation == std.math.maxInt(u64)) return null;
        self.generation += 1;
        if (!settings.enabled or settings.session != .normal_desktop or !settings.qualified_provider_installed)
            return null;
        self.phase = .probing;
        return .{ .generation = self.generation };
    }

    pub fn retire(self: *Gate) void {
        self.phase = .retired;
    }

    fn matches(self: *const Gate, ticket: Ticket, phase: Phase) bool {
        return ticket.generation != 0 and ticket.generation == self.generation and self.phase == phase;
    }

    /// The first completed read-only discovery can only request a fresh
    /// recheck. It cannot itself authorize any ownership attempt.
    pub fn observed(self: *Gate, ticket: Ticket, availability: policy.Availability) bool {
        if (!self.matches(ticket, .probing)) return false;
        if (availability != .none) {
            self.retire();
            return false;
        }
        self.phase = .rechecking;
        return true;
    }

    /// A second complete absence is required immediately before a claim.
    /// This narrows, but cannot remove, the race with another provider.
    pub fn rechecked(self: *Gate, ticket: Ticket, availability: policy.Availability) bool {
        if (!self.matches(ticket, .rechecking)) return false;
        if (availability != .none) {
            self.retire();
            return false;
        }
        self.phase = .may_claim;
        return true;
    }

    /// Consume a one-use claim grant. The caller must use a fresh connection
    /// and a no-queue, no-replacement name request; no other claim is valid.
    pub fn consume(self: *Gate, ticket: Ticket) bool {
        if (!self.matches(ticket, .may_claim)) return false;
        self.phase = .claiming;
        return true;
    }

    /// An ownership result never permits a fallback or retry against a
    /// competing provider. Already-owning and queued replies are unexpected
    /// for a fresh connection and are rejected as well.
    pub fn claimResult(self: *Gate, ticket: Ticket, result: ClaimReply) bool {
        if (!self.matches(ticket, .claiming)) return false;
        if (result != .primary_owner) {
            self.retire();
            return false;
        }
        self.phase = .owned;
        return true;
    }
};

test "startup needs an enabled normal desktop and a qualified installed binary" {
    for (std.enums.values(Session)) |session| {
        for ([_]bool{ false, true }) |enabled| {
            for ([_]bool{ false, true }) |qualified| {
                var gate: Gate = .{};
                const ticket = gate.begin(.{ .session = session, .enabled = enabled, .qualified_provider_installed = qualified });
                try std.testing.expectEqual(enabled and qualified and session == .normal_desktop, ticket != null);
            }
        }
    }
}

test "unknown, running, and activatable results at either discovery stage refuse startup" {
    for (std.enums.values(policy.Availability)) |availability| {
        if (availability == .none) continue;
        var first: Gate = .{};
        const ticket = first.begin(.{ .session = .normal_desktop, .qualified_provider_installed = true }).?;
        try std.testing.expect(!first.observed(ticket, availability));
        try std.testing.expect(!first.consume(ticket));

        var second: Gate = .{};
        const other = second.begin(.{ .session = .normal_desktop, .qualified_provider_installed = true }).?;
        try std.testing.expect(second.observed(other, .none));
        try std.testing.expect(!second.rechecked(other, availability));
        try std.testing.expect(!second.consume(other));
    }
}

test "stale probes and claims cannot restart a retired attempt" {
    var gate: Gate = .{};
    const settings: Settings = .{ .session = .normal_desktop, .qualified_provider_installed = true };
    const old = gate.begin(settings).?;
    try std.testing.expect(gate.observed(old, .none));
    gate.retire();
    try std.testing.expect(!gate.rechecked(old, .none));
    const new = gate.begin(settings).?;
    try std.testing.expect(!gate.observed(old, .none));
    try std.testing.expect(gate.observed(new, .none));
    try std.testing.expect(gate.rechecked(new, .none));
    try std.testing.expect(!gate.consume(old));
    try std.testing.expect(gate.consume(new));
    try std.testing.expect(!gate.consume(new));
    _ = gate.begin(.{ .enabled = false, .session = .normal_desktop, .qualified_provider_installed = true });
    try std.testing.expect(!gate.claimResult(new, .primary_owner));
}

test "only primary ownership on a one-use fresh claim is accepted" {
    for (std.enums.values(ClaimReply)) |reply| {
        var gate: Gate = .{};
        const ticket = gate.begin(.{ .session = .normal_desktop, .qualified_provider_installed = true }).?;
        try std.testing.expect(!gate.claimResult(ticket, .primary_owner));
        try std.testing.expect(gate.observed(ticket, .none));
        try std.testing.expect(!gate.consume(ticket));
        try std.testing.expect(gate.rechecked(ticket, .none));
        try std.testing.expect(gate.consume(ticket));
        try std.testing.expectEqual(reply == .primary_owner, gate.claimResult(ticket, reply));
        try std.testing.expect(!gate.claimResult(ticket, .primary_owner));
    }
}
