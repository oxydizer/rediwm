//! Session-owner custody for a future provider. No installed entry point or
//! service activation is wired here. The only caller in this increment is the
//! disposable supervisor fixture with a real acquired synthetic lease.
//! Production must supply the actual verified local login Publication, an
//! independently qualified installed binary and trusted lifecycle events.
const std = @import("std");
const platform = @import("platform");
const probe = @import("../secret_service/startup_probe.zig");
const socket = @import("../secret_service/lifecycle_socket.zig");
const protocol = @import("../secret_service/lifecycle_channel.zig");

const Pid = platform.child.Pid;
const Handle = platform.child.Handle;
const c = std.c;
extern fn rediwm_secret_supervisor_spawn([*:0]const u8, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8, c_int, *Pid) c_int;

pub const inherited_fd: c_int = 3;
const first_grace_ms = 1000;
const term_grace_ms = 1000;
const kill_grace_ms = 2000;

pub const Owned = struct {
    pid: Pid,
    handle: ?Handle,
    sender: socket.Sender,
    status: ?u32 = null,

    /// A report comes from the verified session owner, not a provider client.
    /// Send failure retires the channel and stops its owned process.
    pub fn report(self: *Owned, event: protocol.Event) !void {
        if (self.handle == null) return error.ProviderRetired;
        self.sender.send(event) catch |err| {
            _ = self.stop(null) catch {};
            return err;
        };
    }

    /// Poll this handle alongside the session's existing process/signal
    /// sources. The original child remains unreaped until this owner stops.
    pub fn exited(self: *const Owned) bool {
        return if (self.handle) |handle| handle.exited() else true;
    }

    /// EOF and terminal reports both inhibit further publishing. Keep the
    /// process identity until it exits, stop the group if it is stuck, and
    /// never wait indefinitely in a session shutdown.
    pub fn stop(self: *Owned, terminal_event: ?protocol.Event) !u32 {
        if (self.handle == null) return self.status orelse error.ProviderNotReaped;
        if (terminal_event) |event| self.sender.send(event) catch {};
        self.sender.close();
        if (!self.awaitExit(first_grace_ms)) {
            self.handle.?.signal(.TERM) catch {};
            if (!self.awaitExit(term_grace_ms)) {
                // The unreaped leader reserves its group identity.
                platform.child.signalGroup(self.pid, .KILL);
                self.handle.?.signal(.KILL) catch {};
                if (!self.awaitExit(kill_grace_ms)) return error.ProviderStopTimedOut;
            }
        }
        // No descendants may outlive their owned provider, even on crash.
        // Signal while the original leader is still reserved, before reap.
        platform.child.signalGroup(self.pid, .KILL);
        const status = platform.child.reap(self.pid) orelse return error.ProviderNotReaped;
        self.handle.?.close();
        self.handle = null;
        self.status = status;
        return status;
    }

    fn awaitExit(self: *const Owned, timeout_ms: i32) bool {
        const handle = self.handle orelse return true;
        const deadline = platform.clock.monotonicMs() + timeout_ms;
        while (true) {
            if (handle.exited()) return true;
            const remaining = deadline - platform.clock.monotonicMs();
            if (remaining <= 0) return false;
            var fds = [_]std.posix.pollfd{.{ .fd = handle.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const result = c.poll(&fds, 1, @intCast(remaining));
            if (result == 0) return handle.exited();
            if (result < 0 and std.posix.errno(result) != .INTR) return false;
        }
    }

    /// Verify the isolated process group is absent after leader collection.
    /// The login supervisor is a subreaper; collect adopted members of this
    /// group only. Never send a signal after the leader PID was released.
    /// An unexpected/ambiguous group query, reused PGID or timeout refuses
    /// the barrier. This does not qualify a child that escapes the group.
    fn groupRetired(self: *const Owned) bool {
        if (self.handle != null or self.status == null) return false;
        const deadline = platform.clock.monotonicMs() + kill_grace_ms;
        while (platform.clock.monotonicMs() < deadline) {
            var status: c_int = 0;
            const result = c.waitpid(-self.pid, &status, c.W.NOHANG);
            if (result > 0) continue;
            if (result < 0) switch (std.posix.errno(result)) {
                .INTR => continue,
                .CHILD => {},
                else => return false,
            };
            const probe_result = c.kill(-self.pid, @enumFromInt(0));
            if (probe_result < 0) return std.posix.errno(probe_result) == .SRCH;
            var fds = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
            _ = c.poll(&fds, 1, 10);
        }
        return false;
    }

    pub fn deinit(self: *Owned) void {
        _ = self.stop(null) catch {};
        // A stuck provider must never cause a replacement launch; caller
        // must treat stop failure as terminal for its supervised session.
        if (self.handle) |handle| handle.close();
        self.handle = null;
    }
};

/// No environment-derived primary flag. Only a successfully acquired
/// Publication from the verified login path qualifies startup. The fixture
/// instantiates the same lease type with its own synthetic login bus.
pub fn start(lease: anytype, enabled: bool, qualified_provider_installed: bool, allocator: std.mem.Allocator, address: []const u8, comptime name: []const u8, path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !?Owned {
    const primary = lease orelse return null;
    if (!enabled or !qualified_provider_installed or !primary.hasPrimaryLease()) return null;
    // A first read-only, non-activating probe at the session boundary.
    // The fresh provider independently performs two complete negative
    // probes immediately before its own one-shot no-queue claim.
    if (probe.availability(allocator, address, name) != .none or !primary.hasPrimaryLease()) return null;

    var pair = try socket.Pair.create();
    defer pair.close();
    const receiver = try pair.receiver.releaseForSpawn();
    var receiver_owned = true;
    defer if (receiver_owned) {
        _ = c.close(receiver);
    };
    var pid: Pid = 0;
    if (rediwm_secret_supervisor_spawn(path.ptr, argv, envp, receiver, &pid) != 0)
        return error.ProviderSpawnFailed;
    _ = c.close(receiver);
    receiver_owned = false;
    const handle = Handle.open(pid) catch |err| {
        pair.sender.close();
        platform.child.signalGroup(pid, .KILL);
        // No arbitrary PID signal: this is the current unreaped child.
        const deadline = platform.clock.monotonicMs() + kill_grace_ms;
        while (platform.clock.monotonicMs() < deadline) {
            if (platform.child.reap(pid) != null) return err;
            var fds = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
            _ = c.poll(&fds, 1, 10);
        }
        return error.ProviderNotReaped;
    };
    const sender = pair.sender;
    pair.sender.fd = null;
    return .{ .pid = pid, .handle = handle, .sender = sender };
}

/// Opt-in bridge inside the real login supervisor's poll loop. The caller
/// must already own both the verified primary lease and the provider handle.
/// Generic activation readiness is NOT an attestation of unlocked input.
/// Authority-ready requires a separately verified lifecycle signal source;
/// only the synthetic compositor exercises that assertion in this increment.
pub const Relay = struct {
    owned: *Owned,
    published: bool = false,
    authority: bool = false,
    retired: bool = false,
    receipt: ?*const fn (u64, protocol.Event) void = null,
    authority_receipt: ?*const fn () void = null,

    pub fn active(self: *const Relay) bool {
        return !self.retired and self.owned.handle != null;
    }

    pub fn fd(self: *const Relay) c_int {
        return if (self.active()) self.owned.handle.?.fd else -1;
    }

    pub fn publishResult(self: *Relay, ok: bool) !void {
        if (!self.active()) return;
        if (!ok) return self.stop(.bus_lost);
        self.published = true;
    }

    pub fn confirmAuthority(self: *Relay) void {
        if (self.active() and self.published) {
            self.authority = true;
            if (self.authority_receipt) |receipt| receipt();
        }
    }

    fn forward(self: *Relay, event: protocol.Event) !void {
        if (!self.active()) return;
        try self.owned.report(event);
        if (self.receipt) |receipt| receipt(self.owned.sender.sequence.next - 1, event);
    }

    pub fn lockChanged(self: *Relay, locked: bool) !void {
        if (locked) return self.forward(.screen_locked);
        if (self.published and self.authority) try self.forward(.ready_unlocked);
    }

    pub fn suspended(self: *Relay) !void {
        // Resume is never an automatic unlock. Only a separate verified
        // compositor unlock report can make a new local prompt possible.
        try self.forward(.suspended);
    }

    /// A deliberately terminal retirement fence. Refuse a positive reply
    /// unless the caller already verified primary lease and authority,
    /// the provider exited cleanly, and its isolated group is gone. This
    /// never restarts the provider, even after later ready/unlock reports.
    pub fn retirementBarrier(self: *Relay, primary: bool) !bool {
        const qualified = primary and self.active() and self.published and self.authority;
        try self.stop(.session_ended);
        const status = self.owned.status orelse return false;
        return qualified and std.posix.W.IFEXITED(status) and std.posix.W.EXITSTATUS(status) == 0 and self.owned.groupRetired();
    }

    pub fn stop(self: *Relay, event: ?protocol.Event) !void {
        self.retired = true;
        self.authority = false;
        self.published = false;
        if (self.owned.handle != null) _ = try self.owned.stop(event);
    }
};
