//! Classic compositor-thread snapshot. No constructor, grant, event source
//! or input callback. Only the disposable host supplies a populated snapshot.
//! An accepted authority challenge alone is insufficient for presentation.
const grant = @import("../session/authority_grant.zig");
const Lease = @This();

owner: *const anyopaque,
ticket: grant.Ticket,
registration: Registration,
topology: u64,
count: usize,
heads: [64]Head = @splat(.{ .id = 0, .commit = 0 }),

// Object identities are compared only, never dereferenced. The future
// physical roster must allocate fresh generations even on address reuse.
pub const Registration = struct {
    seat: *const anyopaque,
    seat_epoch: u64,
    device: *const anyopaque,
    generation: u64,
};

// Frozen slot order. Classic's exact wlr_output commit_seq may wrap to zero.
pub const Head = struct { id: usize, commit: u32 };
pub const Receipt = struct {
    head: Head,
    topology: u64,
    challenge: grant.Challenge,
    presented: bool,
};

// Borrow only for the synchronous check. Never retain the observer, gate,
// selected session string or a slice owned by an output callback.
pub const Live = struct {
    gate: *const grant.Gate,
    observer: *const grant.Observation,
    manager: u64,
    selected: grant.Lease,
    publication: u64,
    seat_name: []const u8,
    registration: Registration,
    topology: u64,
    receipts: []const Receipt,
};

pub fn matches(self: *const Lease, live: Live) bool {
    const challenge = self.ticket.challenge;
    const accepted = live.gate.accepted orelse return false;
    if (!challenge.valid() or !accepted.eql(challenge) or
        !live.gate.current(live.selected, live.publication) or
        !live.observer.tracks(self.ticket, live.selected, live.publication, live.manager, live.seat_name)) return false;

    const bound = self.registration;
    const now = live.registration;
    if (bound.seat_epoch == 0 or bound.generation == 0 or bound.seat != now.seat or
        bound.seat_epoch != now.seat_epoch or bound.device != now.device or bound.generation != now.generation or
        self.topology == 0 or self.topology != live.topology or self.count == 0 or
        self.count > self.heads.len or self.count != live.receipts.len) return false;
    for (live.receipts, 0..) |receipt, i| {
        const head = self.heads[i];
        if (head.id == 0 or !receipt.presented or !receipt.challenge.eql(challenge) or receipt.topology != self.topology or
            receipt.head.id != head.id or receipt.head.commit != head.commit) return false;
        for (self.heads[0..i]) |prior| if (prior.id == head.id) return false;
    }
    return true;
}
