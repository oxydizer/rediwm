//! Noninstalled, synthetic-data-only D-Bus adapter. Never claims the
//! production Secret Service name or uses the current session bus by default.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const fixture = @import("secret_service/fixture.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const wire = dbus.wire;
const C = dbus.Connection;
const bus_name = "org.rediwm.SecretService.Fixture";

const App = struct {
    state: fixture.StateType(wire) = .{},
    named: bool = false,
    failed: bool = false,

    fn from(owner: ?*anyopaque) *App {
        return @ptrCast(@alignCast(owner.?));
    }

    fn hello(owner: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        const reply = result catch {
            self.failed = true;
            return;
        };
        if (reply.kind != .method_return) {
            self.failed = true;
            return;
        }
        _ = conn.subscribe(.{
            .sender = "org.freedesktop.DBus",
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "NameOwnerChanged",
            .owner = self,
            .callback = ownerChanged,
        }, self, subscribed) catch {
            self.failed = true;
        };
    }

    fn subscribed(owner: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        const reply = result catch {
            self.failed = true;
            return;
        };
        if (reply.kind != .method_return) {
            self.failed = true;
            return;
        }
        _ = conn.requestName(bus_name, 4, self, nameResult) catch {
            self.failed = true;
        };
    }

    fn nameResult(owner: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        var reply = result catch {
            self.failed = true;
            return;
        };
        self.named = reply.kind == .method_return and (reply.body.uint32() catch 0) == 1;
        self.failed = !self.named;
    }

    fn ownerChanged(owner: ?*anyopaque, _: *C, message: wire.Message) !void {
        if (!std.mem.eql(u8, message.headers.signature, "sss")) return;
        var body = message.body;
        const name = try body.string();
        const previous = try body.string();
        const next = try body.string();
        try body.done();
        if (wire.validUniqueName(name) and std.mem.eql(u8, name, previous) and next.len == 0)
            from(owner).state.retire(name);
    }

    fn method(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        var out: wire.Writer = .{ .allocator = secure };
        defer out.deinit();
        const sig = from(owner).state.handle(request, &out) catch |err| {
            const name = switch (err) {
                error.NoSession => "org.freedesktop.Secret.Error.NoSession",
                error.NotSupported => "org.freedesktop.DBus.Error.NotSupported",
                error.LimitExceeded => "org.freedesktop.DBus.Error.LimitsExceeded",
                error.OutOfMemory => "org.freedesktop.DBus.Error.NoMemory",
                error.UnknownMethod => "org.freedesktop.DBus.Error.UnknownMethod",
                else => "org.freedesktop.DBus.Error.InvalidArgs",
            };
            return conn.replyError(request, name, "Fixture request could not be completed");
        };
        try conn.reply(request, sig, &out);
    }
};

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 3 or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus")) return error.FixtureBusRequired;
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    const address = std.mem.span(args[2]);
    if (!std.mem.startsWith(u8, address, "unix:path=")) return error.FixtureBusRequired;
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    const display = try wl.Server.create();
    defer display.destroy();
    const app = try secure.create(App);
    defer secure.destroy(app);
    app.* = .{};
    defer app.state.deinit();
    const conn = try C.open(secure, display.getEventLoop(), address);
    defer conn.destroy();
    conn.wipe_buffers = true;

    inline for (.{ "OpenSession", "ReadAlias", "SearchItems", "GetSecrets" }) |member|
        try conn.register(.{ .path = fixture.service_path, .interface = fixture.service_interface, .member = member, .owner = app, .callback = App.method });
    inline for (.{ fixture.collection_path, fixture.default_path }) |path|
        try conn.register(.{ .path = path, .interface = fixture.collection_interface, .member = "CreateItem", .owner = app, .callback = App.method });

    _ = try conn.hello(app, App.hello);
    while (!app.failed and !conn.closed) try display.getEventLoop().dispatch(-1);
    if (app.failed or !app.named) return error.NameNotOwned;
}
