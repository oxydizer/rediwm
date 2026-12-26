//! The logind connection: Hello, the signal owner, subscriptions, PrepareForSleep/PrepareForShutdown and API introspection.

const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const log = std.log.scoped(.power);
const power_mod = @import("power_link.zig");
const login = @import("login_manager.zig");
const activation = @import("activation.zig");
const Manager = power_mod;
const call_timeout_ms = power_mod.call_timeout_ms;
const onDisconnect = Manager.onDisconnect;

pub fn connection(self: *Manager) !*dbus.Connection {
    if (self.conn) |conn| {
        if (!conn.closed) return conn;
        conn.destroy();
        self.conn = null;
        self.resetSignalOwner();
        self.owner_changed = false;
        self.hello_done = false;
        if (self.reset) |reset| reset(self.context);
    }
    const conn = try dbus.Connection.openSystemWithFds(self.allocator, self.loop, self.environ);
    errdefer conn.destroy();
    _ = try conn.hello(self, onHello);
    conn.on_disconnect = .{ .owner = self, .callback = onDisconnect };
    self.conn = conn;
    return conn;
}

pub fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing) return;
    _ = result catch |err| {
        conn.close();
        if (self.unavailable) |unavailable| unavailable(self.context, err);
        return;
    };
    self.hello_done = true;
    if (self.inspect) |inspect| inspect(self.context, conn);
    self.watchSignalOwner(conn) catch return;
    _ = conn.addMatch(login.owner_match, null, null) catch return;
    _ = login.call(conn, .owner, null, self, onSignalOwner, call_timeout_ms) catch |err| {
        log.warn("could not resolve power signal sender: {}", .{err});
    };
}

pub fn onSignalOwner(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing or self.owner_changed or self.conn != conn) return;
    const msg = result catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    const sender = login.authority.busOwnerReply(msg) catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    if (self.owner_generation == std.math.maxInt(u64)) {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    }
    self.signal_sender = self.allocator.dupe(u8, sender) catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    self.subscribeSignals(conn);
    self.syncInhibitors();
    self.watchSession(conn);
}

pub fn subscribeSignals(self: *Manager, conn: *dbus.Connection) void {
    _ = conn.subscribe(login.signal(.sleep, self.signal_sender orelse return, self, onPrepareForSleep), null, null) catch |err| {
        log.warn("could not subscribe to PrepareForSleep: {}", .{err});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
    };
    _ = conn.subscribe(login.signal(.shutdown, self.signal_sender orelse return, self, onPrepareForShutdown), null, null) catch |err| {
        log.warn("could not subscribe to PrepareForShutdown: {}", .{err});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
    };
}

pub fn onPrepareForSleep(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing or self.conn != conn) return;
    if (!currentSignalSender(self, msg)) {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    }
    var reader = msg.body;
    const sleep_starting = reader.boolean() catch {
        log.warn("PrepareForSleep: invalid body", .{});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    reader.done() catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    if (sleep_starting) {
        activation.reportSecretLifecycle(self.environ, .suspended);
        log.info("PrepareForSleep(true): system is suspending; preparing session", .{});
        self.lockForSleep();
        if (self.sleep) |sleep| sleep(self.context, true);
    } else {
        log.info("PrepareForSleep(false): system resumed from sleep; restoring session", .{});
        if (self.sleep_waiting) self.finishSleepWait();
        if (self.sleep) |sleep| sleep(self.context, false);
        // Delay the next sleep too.
        self.syncInhibitors();
    }
}

pub fn onPrepareForShutdown(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing or self.conn != conn) return;
    if (!currentSignalSender(self, msg)) {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    }
    var reader = msg.body;
    const shutdown_starting = reader.boolean() catch {
        log.warn("PrepareForShutdown: invalid body", .{});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    reader.done() catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    if (shutdown_starting) {
        activation.reportSecretLifecycle(self.environ, .session_ended);
        // Preparation runs while delay inhibitors are still active. An
        // early logout can make the display manager start a new greeter
        // while those services are preparing devices for poweroff. Like
        // labwc/niri, leave session termination to systemd's SIGTERM.
        log.info("PrepareForShutdown(true): waiting for session termination", .{});
    } else {
        log.info("PrepareForShutdown(false): shutdown canceled", .{});
    }
}

fn currentSignalSender(self: *Manager, msg: wire.Message) bool {
    const sender = self.signal_sender orelse return false;
    return msg.kind == .signal and login.authority.uniqueOwner(sender) and std.mem.eql(u8, msg.headers.sender orelse return false, sender) and std.mem.eql(u8, msg.headers.signature, "b");
}
