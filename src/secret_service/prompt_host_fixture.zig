//! One disposable two-head prompt. Synthetic seat only. No provider.
//! Keep the owner at a stable address through observer and scene retirement.
const std = @import("std");
const wl = @import("wayland").server.wl;
const grant = @import("../session/authority_grant.zig");
const Observer = @import("../session/authority_observer.zig").Observer;
const Fence = @import("../capture/prompt_fence.zig");
const Modal = @import("prompt_privacy.zig").Modal(.classic);
const seat = @import("seat_fixture.zig");
const mask = @import("prompt_mask.zig");
const Event = @import("session_guard.zig").Event;
const c = std.c;
const Owner = @This();

fn fixtureLease() grant.Lease {
    return .{ .generation = 1, .session = "synthetic-local-login", .uid = std.c.getuid() };
}

modal: Modal,
observer: Observer,
fence: *const Fence,
gate: grant.Gate = .{},
permit: ?Modal.Permit = null,
outputs: [2]usize,
ready: [2]bool = .{ false, false },
consumed: bool = false,
pipe: [2]c_int = .{ -1, -1 },
source: ?*wl.EventSource = null,

// Single compositor-thread fixture. Hold exclusion until the full drain.
var active: ?*Owner = null;

pub const Claim = struct { owner: *const Owner, ticket: grant.Ticket };

pub fn init(loop: *wl.EventLoop, fence: *const Fence, outputs: [2]usize) !Owner {
    if (!fence.blocked or outputs[0] == outputs[1]) return error.Unsealed;
    return .{ .modal = try Modal.init(), .observer = Observer.init(std.heap.page_allocator, loop), .fence = fence, .outputs = outputs };
}

pub fn deinit(self: *Owner) void {
    self.observer.deinit();
    if (self.source) |source| source.remove();
    for (self.pipe) |fd| if (fd >= 0) {
        _ = c.close(fd);
    };
    if (active == self) active = null;
    self.modal.deinit();
}

fn lost(context: *anyopaque) void {
    const self: *Owner = @ptrCast(@alignCast(context));
    self.cancel(.bus_lost);
}

// A private, data-free liveness channel. EOF, errors and unexpected bytes
// are all loss. Neither this channel nor the mock observer can grant input.
fn disconnected(_: c_int, _: wl.EventMask, self: *Owner) c_int {
    self.observer.cancel();
    return 0;
}

fn live(self: *Owner) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = self.pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
    return active == self and self.source != null and self.pipe[0] >= 0 and c.poll(&fds, 1, 0) == 0;
}

pub fn disconnect(self: *Owner) !void {
    if (self.pipe[1] < 0) return error.Revoked;
    _ = c.close(self.pipe[1]);
    self.pipe[1] = -1;
    try self.observer.loop.dispatch(0);
    try self.checkWiped();
}

pub fn arm(self: *Owner) !Claim {
    if (active != null or self.consumed) return error.AlreadyOwned;
    if (!self.fence.blocked or self.permit != null) return error.Unsealed;
    active = self;
    errdefer self.cancel(.bus_lost);
    if (c.pipe(&self.pipe) != 0) return error.NoChannel;
    for (self.pipe) |fd| {
        if (fd < 3 or c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return error.BadDescriptor;
    }
    self.source = try self.observer.loop.addFd(*Owner, self.pipe[0], .{ .readable = true, .hangup = true }, disconnected, self);
    const lease = fixtureLease();
    var nonce: [16]u8 = undefined;
    try @import("../session/login_sys.zig").random(&nonce);
    const challenge = try self.gate.begin(lease, 1, nonce);
    const proof = @import("authority_fixture_evidence.zig").build(challenge, lease, .missing_input) orelse return error.NoObservation;
    self.observer.generation = proof.current_manager_generation;
    self.observer.lease = lease;
    self.observer.challenge = challenge;
    self.observer.observation = proof.observation;
    self.observer.status = .observed;
    self.permit = try seat.begin(&self.observer, &self.modal, .{ .context = self, .revoke = lost });
    return .{ .owner = self, .ticket = proof.observation.ticket };
}

// The caller must have checked commit success, exact present and pixels.
pub fn emptyPresented(self: *Owner, id: usize) !void {
    errdefer self.cancel(.compositor_lost);
    if (!self.live() or !self.fence.blocked or self.modal.phase != .sealing) return error.Unsealed;
    const slot = std.mem.indexOfScalar(usize, &self.outputs, id) orelse return error.TopologyChanged;
    if (self.ready[slot]) return error.DuplicateReceipt;
    self.ready[slot] = true;
}

pub fn enter(self: *Owner, claim: Claim) ![]const u8 {
    if (self.consumed or self.modal.phase != .sealing) return error.Revoked;
    errdefer self.cancel(.compositor_lost);
    const obs = if (self.observer.observation) |*value| value else return error.Revoked;
    const challenge = self.observer.challenge orelse return error.Revoked;
    const lease = self.observer.lease orelse return error.Revoked;
    if (!lease.matches(fixtureLease()) or !challenge.eql(claim.ticket.challenge) or
        !obs.ticket.challenge.eql(challenge) or obs.ticket.manager_generation != claim.ticket.manager_generation or
        self.observer.status != .observed or !self.live() or !self.ready[0] or !self.ready[1] or
        !self.fence.blocked or claim.owner != self or !self.gate.expected(claim.ticket.challenge) or
        self.observer.generation != claim.ticket.manager_generation or !obs.stateComplete() or obs.input_confirmed)
        return error.Revoked;
    self.consumed = true;
    const permit = self.permit orelse return error.Revoked;
    if (!self.modal.sealed(permit, 1)) return error.Unsealed;
    try seat.maskSequence(&self.observer, &self.modal, permit);
    if (!self.live() or !self.fence.blocked) return error.Revoked;
    const view = self.modal.view(permit, 3) orelse return error.Revoked;
    if (!std.mem.eql(u8, view.password, mask.text(4)) or obs.input_confirmed) return error.BadMask;
    return view.password;
}

fn cancel(self: *Owner, comptime event: Event) void {
    if (event == .desktop_confirmed_unlocked) @compileError("loss only");
    if (self.source) |source| source.remove();
    self.source = null;
    self.consumed = true;
    self.gate.revoke();
    self.modal.event(event);
}

pub fn checkWiped(self: *Owner) !void {
    if (self.source != null or !self.fence.blocked or self.modal.phase != .retiring or self.modal.guard.interactive or
        self.gate.pending != null or self.gate.accepted != null or !self.consumed or
        self.modal.password.len != 0 or self.modal.confirmation.len != 0 or
        !std.mem.allEqual(u8, self.modal.password.bytes, 0) or !std.mem.allEqual(u8, self.modal.confirmation.bytes, 0))
        return error.LivePrompt;
}

pub fn cleanPresented(self: *Owner, id: usize, seq: u32) !void {
    try self.checkWiped();
    const slot: u6 = @intCast(std.mem.indexOfScalar(usize, &self.outputs, id) orelse return error.TopologyChanged);
    const permit = self.permit orelse return error.Revoked;
    self.modal.replacement(permit, slot, seq);
    self.modal.presented(permit, slot, seq, true);
}

pub fn drained(self: *Owner) !void {
    try self.checkWiped();
    self.modal.resourcesGone(self.permit orelse return error.Revoked);
    if (self.modal.phase != .idle or self.modal.acquire() != null or active != self) return error.IncompleteRetirement;
    active = null;
}

pub fn offline(loop: *wl.EventLoop) !void {
    var fence: Fence = .{};
    if (init(loop, &fence, .{ 11, 12 })) |_| return error.UnsealedOwner else |err| if (err != error.Unsealed) return err;
    if (!fence.close()) return error.Unsealed;
    const Scenario = enum { missing_head, stale, replaced, foreign, early_eof, focus, lock, sleep, disconnect, ownership };
    for (std.enums.values(Scenario)) |scenario| {
        var owner = try init(loop, &fence, .{ 11, 12 });
        defer owner.deinit();
        var claim = try owner.arm();
        var contender = try init(loop, &fence, .{ 11, 12 });
        defer contender.deinit();
        if (contender.arm()) |_| return error.DoubleOwner else |err| if (err != error.AlreadyOwned) return err;
        try owner.emptyPresented(11);
        if (scenario != .missing_head) try owner.emptyPresented(12);
        if (scenario == .stale) claim.ticket.challenge.nonce[0] ^= 1;
        if (scenario == .foreign) claim.owner = &contender;
        if (scenario == .replaced) owner.observer.lease.?.generation += 1;
        if (scenario == .early_eof) {
            _ = c.close(owner.pipe[1]);
            owner.pipe[1] = -1;
        }
        if (scenario == .missing_head or scenario == .stale or scenario == .foreign or scenario == .replaced or scenario == .early_eof) {
            if (owner.enter(claim)) |_| return error.UnauthorizedSequence else |err| if (err != error.Revoked) return err;
        } else {
            _ = try owner.enter(claim);
            if (owner.enter(claim)) |_| return error.Replay else |err| if (err != error.Revoked) return err;
            switch (scenario) {
                .focus => owner.cancel(.compositor_lost),
                .lock => owner.cancel(.screen_locked),
                .sleep => owner.cancel(.suspended),
                .disconnect => try owner.disconnect(),
                .ownership => owner.cancel(.session_ended),
                else => unreachable,
            }
        }
        try owner.checkWiped();
        if (contender.arm()) |_| return error.EarlyClaim else |err| if (err != error.AlreadyOwned) return err;
        try owner.cleanPresented(11, 2);
        if (owner.modal.phase != .retiring) return error.EarlyRelease;
        try owner.cleanPresented(12, 3);
        try owner.drained();
    }
}
