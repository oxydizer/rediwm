//! Disposable Linux supervisor/child exchange. The registration is synthetic,
//! never a password, keyboard event or installed authority response.
const std = @import("std");
const supervision = @import("../session/secret_service_supervision.zig");
const grant = @import("../session/authority_grant.zig");
const identity = @import("seat_identity_fixture.zig");
const socket = @import("lifecycle_socket.zig");
const posix = std.posix;
const Frame = [64]u8;
extern fn rediwm_fixture_exchange(c_int, c_int, *const grant.Packet, *Frame) c_int;

fn frame(challenge: grant.Challenge, registration: identity.Registration) !Frame {
    if (!registration.matches(registration.device, registration.generation) or
        !std.mem.eql(u8, registration.seat.name, "seat0")) return error.BadSyntheticSeat;
    var result: Frame = @splat(0);
    @memcpy(result[0..48], &grant.encode(.response, challenge));
    @memcpy(result[48..53], registration.seat.name);
    result[53] = registration.seat.id;
    std.mem.writeInt(u64, result[56..64], registration.generation, .little);
    return result;
}

pub fn child(echo: bool) !void {
    if (std.c.getuid() == 0) return error.RootFixture;
    var endpoint = try socket.Receiver.claimInherited(supervision.inherited_fd);
    defer endpoint.close();
    const fd = endpoint.fd.?;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    if (std.c.poll(&fds, 1, 2000) != 1 or fds[0].revents != posix.POLL.IN) return error.NoRequest;
    var packet: grant.Packet = undefined;
    var iov: posix.iovec = .{ .base = &packet, .len = packet.len };
    var msg = std.mem.zeroes(std.c.msghdr);
    msg.iov = @ptrCast(&iov);
    msg.iovlen = 1;
    if (std.c.recvmsg(fd, &msg, posix.MSG.DONTWAIT) != packet.len or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0)
        return error.BadRequest;
    const challenge = try grant.decode(&packet, .challenge);
    const seat: identity.Seat = .{ .id = 1 };
    const device: identity.Device = .{ .seat = &seat };
    var roster: @import("../capture/prompt_fence.zig") = .{};
    var reply = try frame(challenge, try identity.initial(&roster, &device));
    if (echo) @memset(reply[48..], 0); // Correct response challenge, no registration.
    if (std.c.sendto(fd, &reply, reply.len, posix.MSG.NOSIGNAL, null, 0) != reply.len)
        return error.SendRegistration;
    // One response only. Keep the original leader alive until retirement.
    var extra: [1]u8 = undefined;
    if (std.c.poll(&fds, 1, 5000) != 1 or std.c.read(fd, &extra, 1) != 0) return error.ExpectedClose;
}

pub const Exchange = struct {
    owned: supervision.Owned,
    challenge: grant.Challenge,
    manager: u64,
    reply: ?Frame,
    admitted: ?identity.Registration = null,

    pub fn start(published: anytype, relay: *const supervision.Relay, allocator: std.mem.Allocator, address: []const u8, path: [:0]const u8, echo: bool) !Exchange {
        const lease = published.verifiedLease() orelse return error.NoLease;
        const observer = (relay.watch orelse return error.NoObserver).observer;
        const challenge = observer.challenge orelse return error.NoChallenge;
        if (!relay.active() or !relay.published or !(relay.published_lease orelse return error.NoLease).matches(lease) or
            challenge.lease_generation != lease.generation or challenge.publication_generation != relay.publication_generation)
            return error.UnboundRequest;
        const argv = [_:null]?[*:0]const u8{ path.ptr, if (echo) "--synthetic-handoff-echo" else "--synthetic-handoff-child" };
        const envp = [_:null]?[*:0]const u8{};
        var owned = (try supervision.start(@as(?@TypeOf(published), published), true, true, allocator, address,
            "org.rediwm.SecretService.ObserverSink", path, &argv, &envp)) orelse return error.NoHandoffChild;
        errdefer owned.deinit();
        var reply: Frame = undefined;
        if (rediwm_fixture_exchange(owned.sender.fd.?, owned.pid, &grant.encode(.challenge, challenge), &reply) != 0)
            return error.BadHandoffWriter;
        return .{ .owned = owned, .challenge = challenge, .manager = observer.generation, .reply = reply };
    }

    pub fn finish(self: *Exchange) !void {
        const status = try self.owned.stop(null);
        if (!posix.W.IFEXITED(status) or posix.W.EXITSTATUS(status) != 0) return error.ChildFailed;
    }

    pub fn live(self: *const Exchange, relay: *const supervision.Relay) bool {
        // Refuse to seal over an undispatched observer event, a second
        // packet, EOF or an exited child, even with a valid buffered reply.
        var fds = [_]posix.pollfd{
            .{ .fd = self.owned.sender.fd orelse return false, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = relay.observationFd(), .events = posix.POLL.IN, .revents = 0 },
        };
        return fds[1].fd >= 0 and std.c.poll(&fds, fds.len, 0) == 0 and !self.owned.exited();
    }

    pub fn take(self: *Exchange, published: anytype, relay: *const supervision.Relay, gate: *const grant.Gate, registration: identity.Registration) bool {
        const reply = self.reply orelse return false;
        self.reply = null;
        const lease = published.verifiedLease() orelse return false;
        const observer = (relay.watch orelse return false).observer;
        const obs = observer.observation orelse return false;
        const expected = frame(self.challenge, registration) catch return false;
        if (!std.mem.eql(u8, &reply, &expected) or !gate.expected(self.challenge) or
            !relay.active() or !relay.published or relay.verifier != null or
            !(relay.published_lease orelse return false).matches(lease) or
            !(observer.lease orelse return false).matches(lease) or
            relay.watch_generation != self.manager or self.manager != observer.generation or
            observer.status != .observed or obs.input_confirmed or
            !(observer.challenge orelse return false).eql(self.challenge) or
            !obs.tracks(.{ .challenge = self.challenge, .manager_generation = self.manager }, lease,
                relay.publication_generation, self.manager, registration.seat.name)) return false;
        if (!self.live(relay)) return false;
        self.admitted = registration;
        return true;
    }
};
