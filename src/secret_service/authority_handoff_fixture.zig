//! Private-bus harness only. The supervisor owns both the publication and
//! a new socketpair per attempt. No name, caller-supplied fd or public bus
//! message selects the compositor. This models exclusive endpoint custody
//! in one process, not physical input or an installed verifier.
const std = @import("std");
const grant = @import("../session/authority_grant.zig");
const Relay = @import("../session/secret_service_supervision.zig").Relay;
const Pair = @import("lifecycle_socket.zig").Pair;
const identity = @import("seat_identity_fixture.zig");
const posix = std.posix;

pub const Handoff = struct {
    // Never use the live relay's positive gate or mutate its observation.
    gate: grant.Gate = .{},
    pair: ?Pair = null,
    source: ?identity.Registration = null,
    proof: ?grant.Verification = null,
    fence: ?*@import("../capture/prompt_fence.zig") = null,
    modal: ?*@import("prompt_privacy.zig").Modal(.classic) = null,

    pub fn revoke(self: *Handoff) void {
        if (self.fence) |fence| fence.invalidateLease();
        self.fence = null;
        self.gate.revoke();
        const modal = self.modal;
        self.modal = null;
        if (modal) |owner| owner.event(.compositor_lost);
        self.source = null;
        self.proof = null;
        if (self.pair) |*pair| pair.close();
        self.pair = null;
    }

    fn lost(raw: *anyopaque) void {
        const self: *Handoff = @ptrCast(@alignCast(raw));
        self.revoke();
    }

    pub fn unplug(self: *Handoff, device: *const identity.Device) void {
        const source = self.source orelse return;
        if (source.device == device) self.revoke();
    }

    pub fn retired(self: *const Handoff) bool {
        return self.fence == null and self.modal == null and self.pair == null and self.source == null and self.proof == null and
            self.gate.pending == null and self.gate.accepted == null;
    }

    // Track each publication, including cancellation during the first query.
    pub fn issue(self: *Handoff, relay: *const Relay, published: anytype) !void {
        if (!self.retired()) return error.HandoffBusy;
        errdefer self.revoke();
        const lease = published.verifiedLease() orelse return error.NoLease;
        const watch = relay.watch orelse return error.NoWatch;
        const expected = watch.observer.challenge orelse return error.NoChallenge;
        if (!relay.active() or !relay.published or !(relay.published_lease orelse return error.NoLease).matches(lease))
            return error.Unpublished;
        const challenge = try self.gate.begin(lease, relay.publication_generation, expected.nonce);
        if (!challenge.eql(expected)) return error.WrongPublication;
        self.pair = try Pair.create();
        try send(self.pair.?.sender.fd.?, .challenge, challenge);
    }

    pub fn checked(self: *const Handoff, relay: *const Relay, published: anytype, challenge: grant.Challenge, device: *const identity.Device, generation: u64) ?grant.Lease {
        const source = self.source orelse return null;
        const lease = published.verifiedLease() orelse return null;
        const observer = (relay.watch orelse return null).observer;
        const obs = observer.observation orelse return null;
        if (!relay.active() or !relay.published or relay.verifier != null or
            !(relay.published_lease orelse return null).matches(lease) or
            !(observer.lease orelse return null).matches(lease) or
            relay.watch_generation != observer.generation or observer.status != .observed or
            !(observer.challenge orelse return null).eql(challenge) or !obs.ticket.challenge.eql(challenge) or
            obs.input_confirmed or !source.matches(device, generation) or
            !obs.tracks(obs.ticket, lease, relay.publication_generation, observer.generation, source.seat.name)) return null;
        return lease;
    }

    pub fn respond(self: *Handoff, relay: *const Relay, published: anytype, registration: identity.Registration) !void {
        errdefer self.revoke();
        const observer = relay.watch.?.observer;
        var obs = observer.observation orelse return error.NoObservation;
        if (!observer.watchLoss(obs.ticket, .{ .context = self, .revoke = lost })) return error.NoLossFence;
        self.source = registration;
        const pair = self.pair orelse return error.NoEndpoint;
        const challenge = receive(pair.receiver.fd.?, .challenge) orelse return error.NoChallenge;
        if (!self.gate.expected(challenge) or self.checked(relay, published, challenge, registration.device, registration.generation) == null)
            return error.WrongBinding;

        // A second connected peer knows the exact bytes. Its packet cannot
        // reach the supervisor. Even a correct echo lacks independent proof.
        var stranger = try Pair.create();
        defer stranger.close();
        try send(stranger.receiver.fd.?, .response, challenge);
        if (receive(pair.sender.fd.?, .response) != null) return error.WrongSender;
        var echo = self.gate;
        if (echo.accept(challenge, published.verifiedLease().?, null)) return error.EchoGranted;

        // Synthetic registration only. Confirmation is out of band and
        // local to this single exchange, never a claim in the packet.
        if (!obs.confirmInput(obs.ticket, obs.selectedPath() orelse return error.NoPath, true))
            return error.NoSyntheticProof;
        self.proof = .{ .observation = obs, .current_manager_generation = observer.generation };
        try send(pair.receiver.fd.?, .response, challenge);
    }

    pub fn accept(self: *Handoff, relay: *const Relay, published: anytype, device: *const identity.Device, generation: u64) bool {
        var accepted = false;
        defer if (!accepted) self.revoke();
        const pair = self.pair orelse return false;
        defer {
            self.pair.?.close();
            self.pair = null;
            self.proof = null;
        }
        const response = receive(pair.sender.fd.?, .response) orelse return false;
        const lease = self.checked(relay, published, response, device, generation) orelse return false;
        const proof = self.proof orelse return false;
        if (proof.current_manager_generation != relay.watch.?.observer.generation) return false;
        accepted = self.gate.accept(response, lease, proof) and self.gate.current(lease, relay.publication_generation);
        return accepted;
    }
};

fn send(fd: c_int, kind: grant.Kind, challenge: grant.Challenge) !void {
    const bytes = grant.encode(kind, challenge);
    if (std.c.sendto(fd, &bytes, bytes.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0) != bytes.len)
        return error.HandoffSend;
}

fn receive(fd: c_int, kind: grant.Kind) ?grant.Challenge {
    var bytes: grant.Packet = undefined;
    var iov: posix.iovec = .{ .base = &bytes, .len = bytes.len };
    var msg = std.mem.zeroes(std.c.msghdr);
    msg.iov = @ptrCast(&iov);
    msg.iovlen = 1;
    if (std.c.recvmsg(fd, &msg, posix.MSG.DONTWAIT) != bytes.len or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0)
        return null;
    return grant.decode(&bytes, kind) catch null;
}
