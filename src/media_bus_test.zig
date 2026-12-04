//! Test-only private session-bus discovery qualification.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const Client = @import("media/client.zig").Client;
const C = dbus.Connection;
const name = "org.mpris.MediaPlayer2.rediwm_test";

const Fixture = struct {
    ready: bool = false,
    failed: bool = false,
    fn hello(owner: ?*anyopaque, conn: *C, result: C.Failure!dbus.wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        _ = result catch {
            self.failed = true;
            return;
        };
        _ = conn.requestName(name, 4, self, named) catch {
            self.failed = true;
        };
    }
    fn named(owner: ?*anyopaque, _: *C, result: C.Failure!dbus.wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        var msg = result catch {
            self.failed = true;
            return;
        };
        self.ready = msg.kind == .method_return and (msg.body.uint32() catch 0) == 1;
        self.failed = !self.ready;
    }
};

fn waitFixture(loop: *wl.EventLoop, fixture: *Fixture) !void {
    for (0..100) |_| {
        if (fixture.failed) return error.FixtureFailed;
        if (fixture.ready) return;
        try loop.dispatch(50);
    }
    return error.FixtureTimeout;
}

fn waitCount(loop: *wl.EventLoop, client: *Client, count: usize) !void {
    for (0..100) |_| {
        if (client.failed) return error.DiscoveryFailed;
        if (client.playerRegistry().count == count) return;
        try loop.dispatch(50);
    }
    return error.DiscoveryTimeout;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const environ = init.minimal.environ;
    const first = try C.openSession(allocator, loop, environ);
    defer first.destroy();
    var fixture: Fixture = .{};
    _ = try first.hello(&fixture, Fixture.hello);
    try waitFixture(loop, &fixture);

    const client = try Client.create(allocator, loop, environ, null, null);
    defer client.destroy();
    try waitCount(loop, client, 1);
    const old_token = client.playerRegistry().entries[0].state.token;
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].destination(), first.unique_name.?)) return error.WrongOwner;
    first.close();
    try waitCount(loop, client, 0);

    const second = try C.openSession(allocator, loop, environ);
    defer second.destroy();
    var replacement: Fixture = .{};
    _ = try second.hello(&replacement, Fixture.hello);
    try waitFixture(loop, &replacement);
    try waitCount(loop, client, 1);
    if (client.playerRegistry().entries[0].state.token <= old_token) return error.StaleToken;
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].destination(), second.unique_name.?)) return error.WrongOwner;
    second.close();
    try waitCount(loop, client, 0);
    std.debug.print("PASS: private bus initial discovery, disappearance, reappearance and owner epoch\n", .{});
}
