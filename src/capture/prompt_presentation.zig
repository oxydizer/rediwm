//! Only a dedicated empty scene bound to this ledger can qualify. The
//! producer retains each buffer through present and revokes it on loss.
const wlr = @import("wlroots");
pub const ProducerSync = Scene.Sync;
const Scene = @import("prompt_scene.zig");
const Lease = @import("prompt_lease.zig");
const grant = @import("../session/authority_grant.zig");
const Ledger = @This();

pub const Submission = struct { head: Lease.Head, scene: Scene = .{} };
pub const Event = union(enum) {
    // Null denotes a failed or unclassifiable commit.
    commit: ?*@import("wlroots").Buffer,
    gpu_commit: struct { output: *wlr.Output, state: *const wlr.Output.State },
    present: bool,
};
// Share only the ordered evidence checks. A lock guard has no grant
// ticket and must never produce a Lease.Receipt.
pub const Phase = enum {
    pending,
    committed,
    presented,

    pub fn acceptsCpu(self: Phase, expected: ?*wlr.Buffer, candidate: ?*wlr.Buffer) bool {
        return self == .pending and candidate != null and candidate == expected;
    }

    pub fn acceptsPresent(self: Phase, success: bool) bool {
        return self == .committed and success;
    }
};

owner: *const anyopaque,
ticket: grant.Ticket,
fence: *const anyopaque,
topology: u64,
seat_epoch: u64,
submissions: []Submission,
phases: [64]Phase = @splat(.pending),
receipts: [64]Lease.Receipt = undefined,
failed: bool = false,
output_transaction: bool = false,
issued: [64]bool = @splat(false),
submitting: [64]bool = @splat(false),

// Divide a fixed 128 MiB budget across the frozen roster before allocating.
pub fn constructHead(self: *Ledger, i: usize, width: i32, height: i32) !void {
    const n = self.submissions.len;
    if (self.failed or i >= n or n > self.phases.len or width <= 0 or height <= 0 or
        @as(i64, width) * height > @as(i64, @intCast((@as(usize, 32) * 1024 * 1024) / n)))
        return error.InvalidHeadBudget;
    try self.submissions[i].scene.constructEmpty(self.binding(i), width, height);
}

// Dormant. The caller owns the active roster and must never treat a staged
// state as output admission. No ordinary scene or CPU producer fallback.
pub fn constructGpuHead(self: *Ledger, i: usize, renderer: *anyopaque, output: *wlr.Output) !void {
    errdefer self.revoke();
    const n = self.submissions.len;
    if (self.failed or i >= n or n > self.phases.len or output.width <= 0 or output.height <= 0 or
        @as(i64, output.width) * output.height > @as(i64, @intCast(@as(usize, 32 * 1024 * 1024) / n)))
        return error.InvalidHeadBudget;
    for (self.submissions) |*entry| {
        if (entry.scene.gpu) |gpu| {
            if (gpu.producer.output == output) return error.DuplicateOutput;
        } else if (entry.scene.origin != null) return error.MixedProducer;
    }
    try self.submissions[i].scene.constructGpu(self.binding(i), renderer, output);
}

pub fn prepareGpu(self: *Ledger, active: []const usize, id: usize, output: *wlr.Output, state: *wlr.Output.State) !void {
    errdefer self.revoke();
    if (output.commit_seq == 0xffffffff) return error.InvalidSequence;
    const i = self.slot(active, .{ .id = id, .commit = output.commit_seq + 1 }) orelse return error.InvalidRoster;
    for (self.submissions) |*item| if (item.scene.gpu == null) return error.MixedProducer;
    const base = self.buffer(i) orelse return error.MissingProducer;
    if (self.issued[i] or self.phases[i] != .pending or base.width != output.width or base.height != output.height or
        !self.submissions[i].scene.isEmpty(self.binding(i))) return error.InvalidProducer;
    self.output_transaction = true;
    self.issued[i] = true;
    state.* = wlr.Output.State.init();
    errdefer state.finish();
    state.setBuffer(base);
    if (!self.submissions[i].scene.stageGpu(output, state)) return error.InvalidSync;
}

// In-place initialization matters for the embedded damage region. On
// success the caller must finish the state even if the fence is revoked.
pub fn prepareOutput(self: *Ledger, active: []const usize, id: usize, previous: u32, width: i32, height: i32, state: *@import("wlroots").Output.State) bool {
    for (self.submissions) |*item| if (item.scene.gpu != null) return false;
    if (previous == 0xffffffff) return false;
    const i = self.slot(active, .{ .id = id, .commit = previous + 1 }) orelse return false;
    const base = self.buffer(i) orelse return false;
    if (self.issued[i] or self.phases[i] != .pending or base.width != width or base.height != height or
        !self.submissions[i].scene.isEmpty(self.binding(i))) return false;
    self.issued[i] = true;
    state.* = @import("wlroots").Output.State.init();
    state.setBuffer(base);
    return true;
}

// Consume once, immediately before the headless-only commit. testState
// never consumes authority. The GPU path has no submission authority here.
pub fn takePrivate(self: *Ledger, active: []const usize, id: usize, previous: u32, width: i32, height: i32, state: *const wlr.Output.State) bool {
    if (!self.output_transaction or previous == 0xffffffff) return false;
    const i = self.slot(active, .{ .id = id, .commit = previous + 1 }) orelse return false;
    const item = &self.submissions[i];
    const base = self.buffer(i) orelse return false;
    if (!matchesCpuState(state, base, width, height, false) or !self.issued[i] or self.submitting[i] or
        self.phases[i] != .pending or item.scene.gpu != null or !item.scene.isEmpty(self.binding(i))) return false;
    self.submitting[i] = true;
    return true;
}

// The commit event can include backend damage bookkeeping. No layers,
// timeline fields, cropping or other state can qualify this CPU path.
pub fn matchesCpuState(state: *const wlr.Output.State, base: *wlr.Buffer, width: i32, height: i32, observed: bool) bool {
    var fields = state.committed;
    if (!fields.buffer or state.tearing_page_flip or state.buffer != base or
        base.width != width or base.height != height or state.buffer_src_box.width != 0 or
        state.buffer_src_box.height != 0 or state.buffer_dst_box.width != 0 or state.buffer_dst_box.height != 0)
        return false;
    fields.buffer = false;
    if (observed) fields.damage = false;
    return @as(u32, @bitCast(fields)) == 0;
}

pub fn observedCommit(self: *const Ledger, id: usize) bool {
    for (self.submissions, 0..) |item, i| {
        if (item.head.id == id) return self.issued[i] and self.phases[i] != .pending;
    }
    return false;
}

pub fn binding(self: *const Ledger, index: usize) Scene.Binding {
    return .{
        .ledger = self,
        .owner = self.owner,
        .ticket = self.ticket,
        .seat_epoch = self.seat_epoch,
        .topology = self.topology,
        .head = self.submissions[index].head,
    };
}

pub fn buffer(self: *const Ledger, index: usize) ?*@import("wlroots").Buffer {
    if (self.failed or index >= self.submissions.len) return null;
    return self.submissions[index].scene.buffer(self.binding(index));
}

pub fn revoke(self: *Ledger) void {
    self.failed = true;
    for (self.submissions) |*item| item.scene.revoke();
}

fn slot(self: *const Ledger, active: []const usize, head: Lease.Head) ?usize {
    if (self.failed or !self.ticket.challenge.valid() or self.topology == 0 or self.seat_epoch == 0 or
        active.len == 0 or active.len > self.phases.len or active.len != self.submissions.len) return null;
    var found: ?usize = null;
    for (self.submissions, active, 0..) |item, id, i| {
        if (id == 0 or item.head.id != id or self.buffer(i) == null) return null;
        for (self.submissions[0..i]) |prior| {
            if (prior.head.id == id) return null;
        }
        if (head.id == id and head.commit == item.head.commit) found = i;
    }
    return found;
}

fn reject(self: *Ledger) bool {
    // The fence detaches the ledger before dropping any buffers.
    self.failed = true;
    return false;
}

// Different heads may complete in any order. Within one head there must
// be exactly one observed commit followed by exactly one matching present.
pub fn observe(self: *Ledger, active: []const usize, head: Lease.Head, event: Event) bool {
    const i = self.slot(active, head) orelse return self.reject();
    if (!self.submissions[i].scene.isEmpty(self.binding(i))) return self.reject();
    switch (event) {
        .gpu_commit => |event_state| {
            if (!self.output_transaction or !self.issued[i] or self.phases[i] != .pending or
                !self.submissions[i].scene.observeGpu(event_state.output, event_state.state)) return self.reject();
            self.phases[i] = .committed;
        },
        .commit => |candidate| {
            if (self.submissions[i].scene.gpu != null) return self.reject();
            if ((self.output_transaction and !self.submitting[i]) or !self.phases[i].acceptsCpu(self.buffer(i), candidate)) return self.reject();
            self.phases[i] = .committed;
        },
        .present => |success| {
            if (!self.phases[i].acceptsPresent(success)) return self.reject();
            self.receipts[i] = .{ .head = head, .topology = self.topology, .challenge = self.ticket.challenge, .presented = true };
            self.phases[i] = .presented;
        },
    }
    return true;
}

pub fn complete(self: *const Ledger) ?[]const Lease.Receipt {
    const n = self.submissions.len;
    if (self.failed or n == 0 or n > self.phases.len) return null;
    for (self.phases[0..n], 0..) |phase, i| {
        if (self.buffer(i) == null or !self.submissions[i].scene.completionReady(phase == .presented)) return null;
    }
    return self.receipts[0..n];
}

// Stable caller-owned storage. This ledger can never be the old ledger:
// construct fresh CPU scenes only after the old lease is detached. No GPU
// release inference, independent resource-drain signal or reopening API.
pub const Replacement = struct {
    used: bool = false,
    built: bool = false,
    ledger: Ledger = undefined,
    frames: [64]Submission = undefined,
    old: [64]Scene.Retirement = @splat(.{}),
    sizes: [64][2]i32 = undefined,

    pub fn freeze(self: *Replacement, source: *const Ledger) !void {
        if (self.used or !source.output_transaction or source.complete() == null) return error.InvalidSource;
        self.used = true;
        self.ledger = .{
            .owner = self,
            .fence = source.fence,
            .ticket = source.ticket,
            .seat_epoch = source.seat_epoch,
            .topology = source.topology,
            .submissions = self.frames[0..source.submissions.len],
            .output_transaction = true,
        };
        errdefer self.cancel();
        for (source.submissions, 0..) |*item, i| {
            const base = source.buffer(i) orelse return error.InvalidSource;
            if (!source.submitting[i] or item.head.commit == 0xffffffff or
                !self.old[i].arm(&item.scene)) return error.InvalidSource;
            self.sizes[i] = .{ base.width, base.height };
            self.frames[i] = .{ .head = .{ .id = item.head.id, .commit = item.head.commit + 1 } };
        }
    }

    pub fn build(self: *Replacement) !void {
        if (!self.used or self.built or self.ledger.failed) return error.InvalidReplacement;
        self.built = true;
        errdefer self.cancel();
        for (self.sizes[0..self.ledger.submissions.len], 0..) |size, i|
            try self.ledger.constructHead(i, size[0], size[1]);
    }

    pub fn cancel(self: *Replacement) void {
        if (!self.used) return;
        for (&self.old) |*watch| watch.disarm();
        if (self.built) self.ledger.revoke() else self.ledger.failed = true;
    }

    // Necessary only. This says nothing about other retained resources,
    // pending ordinary work, physical planes, lock ownership or capture.
    pub fn replacedAndReleased(self: *const Replacement) bool {
        if (!self.built or self.ledger.complete() == null) return false;
        for (self.old[0..self.ledger.submissions.len]) |watch| if (!watch.destroyed) return false;
        return true;
    }
};
