//! Classic compositor thread. No production producer. A future protected
//! renderer must pin a distinct, exclusively owned empty buffer per head
//! and freeze its exact intended commit before submitting. An ordinary
//! commit, a lock frame or a successful present cannot create this ledger.
const Lease = @import("prompt_lease.zig");
const grant = @import("../session/authority_grant.zig");
const Ledger = @This();

pub const Submission = struct { head: Lease.Head, buffer: *const anyopaque };
pub const Event = union(enum) {
    // Null denotes a failed or unclassifiable commit.
    commit: ?*const anyopaque,
    present: bool,
};
const Phase = enum { pending, committed, presented };

owner: *const anyopaque,
challenge: grant.Challenge,
topology: u64,
seat_epoch: u64,
submissions: []const Submission,
phases: [64]Phase = @splat(.pending),
receipts: [64]Lease.Receipt = undefined,
failed: bool = false,

fn slot(self: *const Ledger, active: []const usize, head: Lease.Head) ?usize {
    if (self.failed or !self.challenge.valid() or self.topology == 0 or self.seat_epoch == 0 or
        active.len == 0 or active.len > self.phases.len or active.len != self.submissions.len) return null;
    var found: ?usize = null;
    for (self.submissions, active, 0..) |item, id, i| {
        if (id == 0 or item.head.id != id) return null;
        for (self.submissions[0..i]) |prior| {
            if (prior.head.id == id or prior.buffer == item.buffer) return null;
        }
        if (head.id == id and head.commit == item.head.commit) found = i;
    }
    return found;
}

fn reject(self: *Ledger) bool {
    self.failed = true;
    return false;
}

// Different heads may complete in any order. Within one head there must
// be exactly one observed commit followed by exactly one matching present.
pub fn observe(self: *Ledger, active: []const usize, head: Lease.Head, event: Event) bool {
    const i = self.slot(active, head) orelse return self.reject();
    switch (event) {
        .commit => |buffer| {
            if (self.phases[i] != .pending or buffer != self.submissions[i].buffer) return self.reject();
            self.phases[i] = .committed;
        },
        .present => |success| {
            if (!success or self.phases[i] != .committed) return self.reject();
            self.receipts[i] = .{ .head = head, .topology = self.topology, .challenge = self.challenge, .presented = true };
            self.phases[i] = .presented;
        },
    }
    return true;
}

pub fn complete(self: *const Ledger) ?[]const Lease.Receipt {
    const n = self.submissions.len;
    if (self.failed or n == 0 or n > self.phases.len) return null;
    for (self.phases[0..n]) |phase| if (phase != .presented) return null;
    return self.receipts[0..n];
}
