//! Apps that keep the session awake over D-Bus, and not with a Wayland surface:
//! Steam, SDL games, mpv, VLC, browsers. While one does, `ext-idle-notify`
//! says nothing, as with a visible Wayland inhibitor (`native_idle.zig`).
const std = @import("std");
const dbus = @import("dbus");
const native = @import("c_native");
const Host = @import("native_desktop.zig").Host;
const service = @import("session/screensaver_service.zig");
const KeepAwake = @This();
const a = std.heap.c_allocator;
const log = std.log.scoped(.keep_awake);

opener: dbus.Opener = .{},
conn: ?*dbus.Connection = null,
port: service.Port = undefined,
inhibitors: @import("session/bus_inhibitors.zig") = .{},

/// Only for a verified login: the name belongs to the user's session.
pub fn start(self: *KeepAwake, host: *Host) !void {
    if (!host.verifiedLogin()) return;
    const address = host.env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
    self.port = .{ .context = host, .inhibit = inhibit, .release = release, .left = left, .activity = activity, .active = active, .lost = lost };
    try self.opener.start(a, host.loop, address, false, self, opened);
}

pub fn deinit(self: *KeepAwake) void {
    self.opener.cancel();
    if (self.conn) |conn| conn.destroy();
    self.inhibitors.clear(a);
    self.* = .{};
}

fn opened(context: ?*anyopaque, result: anyerror!*dbus.Connection) void {
    const self: *KeepAwake = @ptrCast(@alignCast(context.?));
    const conn = result catch |err| return log.warn("session bus unavailable: {t}", .{err});
    self.conn = conn;
    conn.incoming_limit = 64 << 10;
    conn.on_disconnect = .{ .owner = self, .callback = disconnected };
    service.register(conn, &self.port) catch return conn.close();
    _ = conn.hello(self, hello) catch return conn.close();
}

fn hello(context: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
    const self: *KeepAwake = @ptrCast(@alignCast(context.?));
    const msg = result catch return conn.close();
    if (msg.kind != .method_return) return conn.close();
    service.start(conn, &self.port);
}

fn disconnected(context: ?*anyopaque) void {
    const self: *KeepAwake = @ptrCast(@alignCast(context.?));
    service.stop(&self.port);
}

fn lost(context: *anyopaque) void {
    const host = Host.from(context);
    host.keep_awake.inhibitors.clear(a);
    apply(host);
}

fn apply(host: *Host) void {
    native.desktop_keep_awake(host.server, host.keep_awake.inhibitors.count() != 0);
}

fn inhibit(context: *anyopaque, owner: []const u8, app: []const u8, reason: []const u8) anyerror!u32 {
    const host = Host.from(context);
    const cookie = try host.keep_awake.inhibitors.add(a, owner, app, reason);
    apply(host);
    return cookie;
}

fn release(context: *anyopaque, owner: []const u8, cookie: u32) void {
    const host = Host.from(context);
    if (host.keep_awake.inhibitors.remove(a, owner, cookie)) apply(host);
}

fn left(context: *anyopaque, owner: []const u8) void {
    const host = Host.from(context);
    if (host.keep_awake.inhibitors.drop(a, owner)) apply(host);
}

fn activity(context: *anyopaque) void {
    native.desktop_note_activity(Host.from(context).server);
}

fn active(context: *anyopaque) bool {
    return native.desktop_displays_dark(Host.from(context).server);
}
