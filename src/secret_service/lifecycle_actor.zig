//! Nonpublic lifecycle adapter for a single-threaded vault daemon.
//! Caller owns a verified inherited control endpoint and an explicit bus.
//! This module does not acquire a service name, open a vault or start a
//! prompt. The fixture uses the same adapter on a disposable private bus.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const socket = @import("lifecycle_socket.zig");
const protocol = @import("lifecycle_channel.zig");
const policy = @import("session_guard.zig");

pub const Runtime = struct {
    receiver: socket.Receiver,
    lifecycle: protocol.Lifecycle = .{},

    pub fn claimInherited(fd: c_int) !Runtime {
        return .{ .receiver = try socket.Receiver.claimInherited(fd) };
    }

    pub fn close(self: *Runtime) void {
        self.receiver.close();
    }

    pub fn drain(self: *Runtime, state: anytype, actor: anytype) socket.Drain {
        return self.receiver.drain(&self.lifecycle, state, actor);
    }

    pub fn stop(self: *Runtime, state: anytype, actor: anytype) void {
        self.receiver.close();
        _ = self.lifecycle.lost(state, actor);
    }

    pub fn beginPrompt(self: *Runtime) ?policy.Ticket {
        return self.lifecycle.beginLocal();
    }

    /// Call only after draining control. If a completed operation is stale,
    /// finishLocal locks it again and stops the provider connection.
    pub fn finishPrompt(self: *Runtime, state: anytype, actor: anytype, ticket: policy.Ticket) bool {
        return self.lifecycle.finishLocal(state, actor, ticket);
    }

    pub fn cancelPrompt(self: *Runtime) void {
        self.lifecycle.guard.cancelPrompt();
    }

    /// A public vault Lock never attests desktop unlock. It only clears local
    /// authentication and pending prompt state without changing interactivity.
    pub fn localVaultLocked(self: *Runtime) void {
        self.lifecycle.guard.vault_authenticated = false;
        self.cancelPrompt();
    }

    pub fn interactive(self: *const Runtime) bool {
        return !self.lifecycle.terminal and self.lifecycle.guard.interactive;
    }
};

/// Stable handler owners are removed before their path buffers can be reused.
/// Do not rely on model IDs: a partially registered route is still retired.
pub fn retireRoutes(conn: *dbus.Connection, sessions: anytype, items: anytype, prompt: anytype) void {
    for (sessions) |*route| {
        conn.unregisterMethodsByOwner(route);
        route.id = 0;
    }
    for (items) |*route| {
        conn.unregisterMethodsByOwner(route);
        route.id = 0;
    }
    conn.unregisterMethodsByOwner(prompt);
    prompt.id = 0;
}

/// A stream may already have transmitted a partial message. Never discard
/// the unsent suffix and keep using that stream, or flush a stale secret
/// response after a trusted lock. Terminate and wipe instead.
pub fn rejectQueuedOutput(conn: *const dbus.Connection) !void {
    if (conn.closed or conn.write_buf.items.len != conn.write_offset or conn.write_fds.items.len != 0)
        return error.UnsafePendingBusOutput;
}

/// Install a transport source whose callback is owned by the lifecycle
/// adapter. The separate D-Bus timer remains installed for pending calls.
/// Caller must drain before read, again before write, and at each dispatch
/// and authentication publication boundary. No other caller may flush.
pub fn installBusSource(conn: *dbus.Connection, loop: *wl.EventLoop, comptime Owner: type, callback: anytype, owner: Owner) !void {
    if (conn.source) |source| source.remove();
    conn.source = null;
    conn.source = try loop.addFd(Owner, conn.fd, .{ .readable = true }, callback, owner);
    try conn.interest();
}
