//! Following the login session: its Lock signal, LockedHint, disconnects and the logind name owner.

const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const log = std.log.scoped(.power);
const power_mod = @import("power_link.zig");
const login = @import("login_manager.zig");
const activation = @import("activation.zig");
const Manager = power_mod;
const call_timeout_ms = power_mod.call_timeout_ms;
const OwnerRequest = Manager.OwnerRequest;

/// REDIWM_LOGIN_SESSION, set only for a login rediwm-session
/// verified with logind; nested and test sessions have none.
pub fn loginSessionId(self: *Manager) ?[]const u8 {
    const id = self.session_id orelse return null;
    return if (id.len == 0) null else id;
}

pub fn watchSession(self: *Manager, conn: *dbus.Connection) void {
    if (self.session_path != null or self.session_pending) return;
    const id = self.session_id orelse return;
    if (id.len == 0) return;
    const sender = self.signal_sender orelse return;
    if (!login.authority.uniqueOwner(sender) or self.owner_generation == std.math.maxInt(u64)) {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    }
    const ctx = self.allocator.create(OwnerRequest) catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    ctx.* = .{ .manager = self, .generation = self.owner_generation };
    _ = login.call(conn, .{ .session = id }, sender, ctx, onSession, call_timeout_ms) catch |err| {
        self.allocator.destroy(ctx);
        log.warn("could not look up the logind session: {}", .{err});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    self.session_pending = true;
}

pub fn onSession(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const ctx: *OwnerRequest = @ptrCast(@alignCast(owner orelse return));
    const self = ctx.manager;
    defer self.allocator.destroy(ctx);
    if (self.conn != conn or !login.authority.current(self.owner_generation, ctx.generation)) return;
    self.session_pending = false;
    if (self.closing) return;
    defer if (self.session_resolved) |notify| notify(self.context);
    const msg = result catch |err| {
        log.warn("could not look up the logind session: {}", .{err});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    const sender = self.signal_sender orelse {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    const id = self.session_id orelse {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    const path = login.authority.sessionPathReply(msg, sender, id, login.owns_session) catch {
        log.warn("logind has no verified session path for this login: {s}", .{msg.headers.error_name orelse "invalid reply"});
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    self.session_path = self.allocator.dupe(u8, path) catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    // Every session's Lock comes from the same sender; ours is picked out
    // by path in the handler, so the registration owns no strings. A queued
    // subscription is NOT a confirmed authority-ready observation.
    _ = conn.subscribe(login.signal(.lock, sender, self, onSessionLock), null, null) catch |err| {
        log.warn("could not follow logind lock requests: {}", .{err});
        self.forgetSession();
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    };
    self.session_generation = ctx.generation;
    self.syncLockedHint();
}

pub fn forgetSession(self: *Manager) void {
    if (self.session_path) |path| self.allocator.free(path);
    self.session_path = null;
    self.session_generation = null;
    self.session_pending = false;
    self.locked_hint = null;
}

pub fn onSessionLock(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing or self.conn != conn) return;
    const ours = self.session_path orelse return;
    if (!std.mem.eql(u8, msg.headers.path orelse return, ours)) return;
    if (!login.authority.current(self.owner_generation, self.session_generation) or
        !login.authority.lockSignal(msg, self.signal_sender orelse "", ours)) {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        return;
    }
    log.info("logind asked to lock the session", .{});
    _ = self.lock(self.context);
}

pub fn syncLockedHint(self: *Manager) void {
    const path = self.session_path orelse return;
    const conn = self.conn orelse return;
    const sender = self.signal_sender orelse return;
    if (conn.closed or !login.authority.current(self.owner_generation, self.session_generation) or self.locked_hint == self.locked) return;
    _ = login.call(conn, .{ .locked_hint = .{ .path = path, .locked = self.locked } }, sender, null, null, call_timeout_ms) catch |err| {
        log.warn("could not update the session's LockedHint: {}", .{err});
        return;
    };
    self.locked_hint = self.locked;
}

pub fn onDisconnect(owner: ?*anyopaque) void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (!self.closing) activation.reportSecretLifecycle(self.environ, .authority_lost);
    self.resetSignalOwner();
    self.hello_done = false;
}

pub fn onOwnerChanged(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (self.closing or self.conn != conn) return;
    const next = login.changedOwner(msg) catch {
        activation.reportSecretLifecycle(self.environ, .authority_lost);
        self.owner_changed = true;
        conn.unregisterSignalsByOwner(self);
        self.resetSignalOwner();
        try self.watchSignalOwner(conn);
        return;
    } orelse return;
    activation.reportSecretLifecycle(self.environ, .authority_lost);
    self.owner_changed = true;
    conn.unregisterSignalsByOwner(self);
    try self.watchSignalOwner(conn);
    self.resetSignalOwner();
    if (next.len == 0 or self.owner_generation == std.math.maxInt(u64)) return;
    self.signal_sender = try self.allocator.dupe(u8, next);
    self.subscribeSignals(conn);
    self.syncInhibitors();
    self.watchSession(conn);
}

pub fn watchSignalOwner(self: *Manager, conn: *dbus.Connection) !void {
    try conn.registerSignal(login.signal(.owner_changed, null, self, onOwnerChanged));
}
