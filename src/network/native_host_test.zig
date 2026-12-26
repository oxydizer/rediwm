//! The shared D-Bus manager can run without a compositor or real network.
//! Exercise actual wire requests on a private connected socket.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const network = @import("manager.zig");
const Presence = @import("config").taskbar_items.Presence;
const sys = std.posix.system;

const Fixture = struct {
    presence: Presence = .{},
    offline: bool = false,
    presence_calls: usize = 0,
    offline_calls: usize = 0,
    refreshes: usize = 0,
    interested: bool = false,

    fn from(ctx: *anyopaque) *@This() {
        return @ptrCast(@alignCast(ctx));
    }
    fn presenceChanged(ctx: *anyopaque, value: Presence) void {
        const self = from(ctx);
        self.presence = value;
        self.presence_calls += 1;
    }
    fn offlineChanged(ctx: *anyopaque, value: bool) void {
        const self = from(ctx);
        self.offline = value;
        self.offline_calls += 1;
    }
    fn refresh(ctx: *anyopaque) void {
        from(ctx).refreshes += 1;
    }
    fn interestedView(ctx: *anyopaque) bool {
        return from(ctx).interested;
    }
    fn port(self: *@This(), loop: *wl.EventLoop, env: std.process.Environ) network.Port {
        return .{ .context = self, .loop = loop, .env = env, .presenceChanged = presenceChanged, .offlineChanged = offlineChanged, .refresh = refresh, .interested = interestedView, .async_connect = true };
    }
};

test "native network host publishes only presence and offline edges and verifies real toggle wire requests" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const entries = [_:null]?[*:0]const u8{"DBUS_SYSTEM_BUS_ADDRESS=unix:path=/dev/null/not-a-socket"};
    const env: std.process.Environ = .{ .block = .{ .slice = entries[0..1 :null] } };
    var fixture: Fixture = .{};
    const manager = try network.Manager.create(fixture.port(loop, env));
    defer manager.destroy();
    try std.testing.expect(manager.conn == null and manager.opener.callback == null);
    try std.testing.expect(!manager.available);

    // Adopt a private peer in place of authentication. No external bus or
    // actual network configuration can be touched by this fixture.
    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    manager.conn = try dbus.Connection.adoptAuthenticated(std.heap.c_allocator, loop, fds[0], false);
    manager.conn.?.unique_name = try std.heap.c_allocator.dupe(u8, ":1.42");
    manager.owner.set(":1.7");
    manager.available = true;
    manager.enabled = true;
    manager.device.set("/org/freedesktop/NetworkManager/Devices/1");
    manager.state = 20;
    manager.refresh();
    manager.refresh();
    try std.testing.expect(fixture.presence.wifi and !fixture.presence.wired and fixture.offline);
    try std.testing.expectEqual(@as(usize, 1), fixture.presence_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.offline_calls);

    manager.toggle();
    try manager.conn.?.flush();
    try std.testing.expect(manager.busy and manager.enabled); // no optimistic change
    var buf: [4096]u8 = undefined;
    const n = sys.recv(fds[1], &buf, buf.len, 0);
    try std.testing.expect(n > 0);
    var request = try wire.decode(buf[0..@intCast(n)]);
    try std.testing.expectEqualStrings(":1.7", request.headers.destination.?);
    try std.testing.expectEqualStrings(network.root, request.headers.path.?);
    try std.testing.expectEqualStrings(network.properties, request.headers.interface.?);
    try std.testing.expectEqualStrings("Set", request.headers.member.?);
    try std.testing.expectEqualStrings("ssv", request.headers.signature);
    try std.testing.expectEqualStrings(network.nm, try request.body.string());
    try std.testing.expectEqualStrings("WirelessEnabled", try request.body.string());
    try std.testing.expectEqualStrings("b", try request.body.variant());
    try std.testing.expect(!try request.body.boolean());

    // A rejection cannot alter the confirmed enabled state.
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    var reply = try wire.encode(std.testing.allocator, .error_reply, 0, 88, .{ .reply_serial = request.serial, .sender = ":1.7", .error_name = "org.freedesktop.DBus.Error.AccessDenied" }, &body);
    defer reply.deinit();
    try std.testing.expectEqual(@as(isize, @intCast(reply.bytes.items.len)), sys.write(fds[1], reply.bytes.items.ptr, reply.bytes.items.len));
    var attempts: usize = 0;
    while (manager.busy and attempts < 50) : (attempts += 1) try loop.dispatch(20);
    try std.testing.expect(!manager.busy and manager.enabled);
    manager.reset();
    try std.testing.expect(!fixture.presence.wifi and !fixture.offline);
    try std.testing.expectEqual(@as(usize, 2), fixture.presence_calls);
    try std.testing.expectEqual(@as(usize, 2), fixture.offline_calls);
}
