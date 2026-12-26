//! Session-owned lifecycle transport. No public listener or bus connection.
//! Pair.create is the only producer of the private channel. Future spawn
//! code must pass just the receiver endpoint, not a name or environment
//! selector, and close the supervisor copy immediately after spawn. The
//! daemon claims that explicitly inherited endpoint before any public I/O.
//! The descriptor's type is defensive validation, not peer authentication;
//! trust comes from the verified supervisor's dedicated spawn/FD custody.
const std = @import("std");
const protocol = @import("lifecycle_channel.zig");
const c = std.c;
const posix = std.posix;

fn closeFd(fd: *?c_int) void {
    if (fd.*) |owned| {
        fd.* = null;
        _ = c.close(owned);
    }
}

pub const Sender = struct {
    fd: ?c_int,
    sequence: protocol.Sender = .{},

    pub fn close(self: *Sender) void {
        closeFd(&self.fd);
    }

    /// A failed, partial, or would-block send invalidates the whole channel.
    /// No retry except EINTR, no packet coalescing, and no sequence reuse.
    /// Caller must stop/reap its owned provider on failure.
    pub fn send(self: *Sender, event: protocol.Event) !void {
        const fd = self.fd orelse return error.LifecycleClosed;
        errdefer self.close();
        const packet = try self.sequence.take(event);
        while (true) {
            const got = c.sendto(fd, &packet, packet.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
            if (got == packet.len) return;
            if (got < 0 and posix.errno(got) == .INTR) continue;
            return error.LifecycleSendFailed;
        }
    }
};

/// The drain is bounded: if a compromised/spinning peer supplies a flood,
/// stop locked rather than delay security transitions or dispatch public work.
/// A caller may dispatch or publish authentication only after a drain returns
/// quiet or retired; retired does not imply the vault is unlocked.
pub const Drain = enum { quiet, retired, stopped };
const max_packets_per_drain = 64;

pub const Receiver = struct {
    fd: ?c_int,

    pub fn close(self: *Receiver) void {
        closeFd(&self.fd);
    }

    /// Transfer custody solely to the trusted daemon spawn adapter. That
    /// adapter owns this endpoint until it closes or the daemon claims it.
    pub fn releaseForSpawn(self: *Receiver) !c_int {
        const fd = self.fd orelse return error.LifecycleClosed;
        self.fd = null;
        return fd;
    }

    /// Claim the designated inherited fd, never a client-provided fd.
    /// Restore CLOEXEC immediately; all receive operations are nonblocking.
    /// This consumes the fd on success or failure (except standard streams).
    pub fn claimInherited(fd: c_int) !Receiver {
        if (fd < 3) return error.InvalidLifecycleDescriptor;
        var self: Receiver = .{ .fd = fd };
        errdefer self.close();
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) != 0)
            return error.InvalidLifecycleDescriptor;
        var kind: c_int = 0;
        var kind_len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.TYPE, &kind, &kind_len) != 0 or
            kind_len != @sizeOf(c_int) or kind != posix.SOCK.SEQPACKET)
            return error.InvalidLifecycleDescriptor;
        var peer: c.sockaddr = undefined;
        var peer_len: c.socklen_t = @sizeOf(c.sockaddr);
        if (c.getpeername(fd, &peer, &peer_len) != 0 or peer.family != posix.AF.UNIX)
            return error.InvalidLifecycleDescriptor;
        return self;
    }

    fn stop(self: *Receiver, lifecycle: *protocol.Lifecycle, state: anytype, actor: anytype) Drain {
        self.close();
        _ = lifecycle.lost(state, actor);
        return .stopped;
    }

    /// Read each complete packet in order without accepting stream fragments,
    /// truncated messages or ancillary descriptors. No control buffer means
    /// the kernel discards ancillary data; CTRUNC then forces termination.
    /// A queued terminal packet is applied before closing the channel.
    pub fn drain(self: *Receiver, lifecycle: *protocol.Lifecycle, state: anytype, actor: anytype) Drain {
        const fd = self.fd orelse return self.stop(lifecycle, state, actor);
        if (lifecycle.terminal) return self.stop(lifecycle, state, actor);
        var result: Drain = .quiet;
        var received: usize = 0;
        while (received < max_packets_per_drain) {
            var bytes: protocol.Packet = undefined;
            var iov: posix.iovec = .{ .base = &bytes, .len = bytes.len };
            var msg: c.msghdr = std.mem.zeroes(c.msghdr);
            msg.iov = @ptrCast(&iov);
            msg.iovlen = 1;
            const got = c.recvmsg(fd, &msg, posix.MSG.DONTWAIT);
            if (got < 0) switch (posix.errno(got)) {
                .INTR => continue,
                .AGAIN => return result,
                else => return self.stop(lifecycle, state, actor),
            };
            if (got != bytes.len or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0)
                return self.stop(lifecycle, state, actor);
            received += 1;
            switch (lifecycle.packet(state, actor, &bytes, false)) {
                .none => {},
                .lock_and_retire => result = .retired,
                .stop_locked => {
                    self.close();
                    return .stopped;
                },
            }
        }
        // Do not return to public work with an unproven empty control queue.
        return self.stop(lifecycle, state, actor);
    }
};

pub const Pair = struct {
    sender: Sender,
    receiver: Receiver,

    pub fn create() !Pair {
        var fds: [2]c_int = undefined;
        if (c.socketpair(posix.AF.UNIX, posix.SOCK.SEQPACKET | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0, &fds) != 0)
            return error.LifecycleSocketFailed;
        if (fds[0] < 3 or fds[1] < 3) {
            _ = c.close(fds[0]);
            _ = c.close(fds[1]);
            return error.InvalidLifecycleDescriptor;
        }
        return .{ .sender = .{ .fd = fds[0] }, .receiver = .{ .fd = fds[1] } };
    }

    pub fn close(self: *Pair) void {
        self.sender.close();
        self.receiver.close();
    }
};

const Actor = struct {
    locked: bool = true,
    routes: bool = false,
    prompt: bool = false,
    dropped: bool = false,
    retirements: usize = 0,

    pub fn retireForLifecycle(self: *Actor) void {
        self.locked = true;
    }
    pub fn isLocked(self: *const Actor) bool {
        return self.locked;
    }
    pub fn retireRoutesAndPrompt(self: *Actor) !void {
        if (!self.locked) return error.ModelNotLocked;
        self.retirements += 1;
        self.routes = false;
        self.prompt = false;
    }
    pub fn dropConnection(self: *Actor) void {
        self.dropped = true;
        self.routes = false;
        self.prompt = false;
    }
};

test "private socketpair ordered drain and stale authentication after lock" {
    var pair = try Pair.create();
    defer pair.close();
    const inherited = try pair.receiver.releaseForSpawn();
    // Model exec inheritance: only designated fd, promptly restore CLOEXEC.
    try std.testing.expectEqual(@as(c_int, 0), c.fcntl(inherited, c.F.SETFD, @as(c_int, 0)));
    var receiver = try Receiver.claimInherited(inherited);
    defer receiver.close();
    try std.testing.expect(c.fcntl(inherited, c.F.GETFD) & posix.FD_CLOEXEC != 0);
    var lifecycle: protocol.Lifecycle = .{};
    var actor: Actor = .{};
    try std.testing.expectEqual(Drain.quiet, receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(lifecycle.beginLocal() == null);
    try pair.sender.send(.ready_unlocked);
    try std.testing.expectEqual(Drain.quiet, receiver.drain(&lifecycle, &actor, &actor));
    const stale = lifecycle.beginLocal().?;
    actor.routes = true;
    actor.prompt = true;
    try pair.sender.send(.screen_locked);
    try pair.sender.send(.suspended);
    try pair.sender.send(.ready_unlocked);
    try std.testing.expectEqual(Drain.retired, receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(actor.locked and !actor.routes and !actor.prompt and !actor.dropped);
    try std.testing.expectEqual(@as(usize, 2), actor.retirements);
    try std.testing.expect(lifecycle.beginLocal() != null);
    actor.locked = false; // late synthetic authentication result
    try std.testing.expect(!lifecycle.finishLocal(&actor, &actor, stale));
    try std.testing.expect(actor.locked and actor.dropped);
    try std.testing.expectEqual(Drain.stopped, receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(receiver.fd == null);
}

test "packet size mismatch including kernel truncation and EOF terminate" {
    const valid = try protocol.encode(1, .ready_unlocked);
    var oversized: [protocol.packet_len + 1]u8 = @splat(0);
    @memcpy(oversized[0..protocol.packet_len], &valid);
    for ([_][]const u8{ valid[0..0], valid[0..15], &oversized }) |bad| {
        var pair = try Pair.create();
        defer pair.close();
        var actor: Actor = .{ .locked = false, .routes = true, .prompt = true };
        var lifecycle: protocol.Lifecycle = .{};
        try std.testing.expectEqual(@as(isize, @intCast(bad.len)), c.sendto(pair.sender.fd.?, bad.ptr, bad.len, posix.MSG.NOSIGNAL, null, 0));
        try std.testing.expectEqual(Drain.stopped, pair.receiver.drain(&lifecycle, &actor, &actor));
        try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.prompt);
        try std.testing.expect(pair.receiver.fd == null);
    }
    var pair = try Pair.create();
    defer pair.close();
    var actor: Actor = .{};
    var lifecycle: protocol.Lifecycle = .{};
    try pair.sender.send(.ready_unlocked);
    pair.sender.close();
    try std.testing.expectEqual(Drain.stopped, pair.receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(actor.locked and actor.dropped and lifecycle.beginLocal() == null);
}

test "receiver stop on terminal report and sender failure closes channel" {
    for ([_]protocol.Event{ .bus_lost, .compositor_lost, .session_ended }) |event| {
        var pair = try Pair.create();
        defer pair.close();
        var actor: Actor = .{ .locked = false, .routes = true, .prompt = true };
        var lifecycle: protocol.Lifecycle = .{};
        try pair.sender.send(event);
        try std.testing.expectEqual(Drain.stopped, pair.receiver.drain(&lifecycle, &actor, &actor));
        try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.prompt);
        try std.testing.expectError(error.LifecycleSendFailed, pair.sender.send(.ready_unlocked));
        try std.testing.expect(pair.sender.fd == null);
    }
}

test "sender backpressure is not a lost lock event: it closes and drain locks" {
    var pair = try Pair.create();
    defer pair.close();
    var actor: Actor = .{ .locked = false, .routes = true, .prompt = true };
    var lifecycle: protocol.Lifecycle = .{};
    var closed = false;
    for (0..65536) |_| {
        pair.sender.send(.screen_locked) catch |err| {
            try std.testing.expectEqual(error.LifecycleSendFailed, err);
            closed = true;
            break;
        };
    }
    try std.testing.expect(closed and pair.sender.fd == null);
    try std.testing.expectEqual(Drain.stopped, pair.receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.prompt);
}

test "inherited stream descriptor is rejected and consumed" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0, &fds));
    defer _ = c.close(fds[0]);
    try std.testing.expectError(error.InvalidLifecycleDescriptor, Receiver.claimInherited(fds[1]));
    try std.testing.expectEqual(@as(c_int, -1), c.fcntl(fds[1], c.F.GETFD));
}

test "unexpected ancillary rights retire the channel instead of accepting a descriptor" {
    var pair = try Pair.create();
    defer pair.close();
    var actor: Actor = .{ .locked = false, .routes = true, .prompt = true };
    var lifecycle: protocol.Lifecycle = .{};
    const packet = try protocol.encode(1, .ready_unlocked);
    var iov: posix.iovec_const = .{ .base = &packet, .len = packet.len };
    const header_data = comptime std.mem.alignForward(usize, @sizeOf(c.cmsghdr), @sizeOf(usize));
    var control: [std.mem.alignForward(usize, header_data + @sizeOf(c_int), @sizeOf(usize))]u8 align(@alignOf(c.cmsghdr)) = @splat(0);
    const header: *c.cmsghdr = @ptrCast(&control);
    header.* = .{ .len = header_data + @sizeOf(c_int), .level = posix.SOL.SOCKET, .type = c.SCM.RIGHTS };
    @as(*c_int, @ptrCast(@alignCast(&control[header_data]))).* = pair.sender.fd.?;
    var message: c.msghdr_const = std.mem.zeroes(c.msghdr_const);
    message.iov = @ptrCast(&iov);
    message.iovlen = 1;
    message.control = &control;
    message.controllen = control.len;
    try std.testing.expectEqual(@as(isize, packet.len), c.sendmsg(pair.sender.fd.?, &message, posix.MSG.NOSIGNAL));
    try std.testing.expectEqual(Drain.stopped, pair.receiver.drain(&lifecycle, &actor, &actor));
    try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.prompt);
}
