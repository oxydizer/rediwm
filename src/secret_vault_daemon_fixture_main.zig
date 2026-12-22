//! Noninstalled test daemon for synthetic vault data. It never claims
//! org.freedesktop.secrets, locates a user's vault, or accepts a passphrase
//! from D-Bus/argv. All unlock inputs below are synthetic test constants.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const model = @import("secret_service/daemon_state.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const wire = dbus.wire;
const C = dbus.Connection;
const bus_name = "org.rediwm.SecretService.VaultFixture";
const test_password = "synthetic private-bus vault password";

const App = struct {
    state: model.StateType(wire),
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
        // Subscribe before taking the service name: no client session can
        // exist before connection retirement notifications are installed.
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
        // No queueing or replacement, even on the private fixture name.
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
        reply.body.done() catch {
            self.named = false;
        };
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
        const self = from(owner);
        if (!self.named) return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Vault fixture name is not owned");
        var out: wire.Writer = .{ .allocator = secure };
        defer out.deinit();
        const sig = self.state.handle(request, &out) catch |err| {
            const name = switch (err) {
                error.VaultLocked => "org.freedesktop.Secret.Error.IsLocked",
                error.NotSupported => "org.freedesktop.DBus.Error.NotSupported",
                error.UnknownMethod => "org.freedesktop.DBus.Error.UnknownMethod",
                error.UnknownProperty => "org.freedesktop.DBus.Error.UnknownProperty",
                error.LimitExceeded => "org.freedesktop.DBus.Error.LimitsExceeded",
                error.OutOfMemory => "org.freedesktop.DBus.Error.NoMemory",
                else => "org.freedesktop.DBus.Error.InvalidArgs",
            };
            return conn.replyError(request, name, "Vault fixture request could not be completed");
        };
        try conn.reply(request, sig, &out);
    }
};

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 6 or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
        !std.mem.eql(u8, std.mem.span(args[3]), "--fixture-dir")) return error.ExplicitFixtureRequired;
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    const address = std.mem.span(args[2]);
    if (!std.mem.startsWith(u8, address, "unix:path=")) return error.ExplicitFixtureRequired;
    // The test harness supplies a fresh, disposable runtime directory.
    // Refuse ordinary session buses and ordinary vault paths.
    const runtime = init.minimal.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.ExplicitFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.startsWith(u8, std.fs.path.basename(runtime), "rediwm-vault-daemon-"))
        return error.ExplicitFixtureRequired;
    const expected_bus = try std.fmt.allocPrint(init.gpa, "unix:path={s}/bus", .{runtime});
    defer init.gpa.free(expected_bus);
    const expected_dir = try std.fmt.allocPrint(init.gpa, "{s}/vault", .{runtime});
    defer init.gpa.free(expected_dir);
    if (!std.mem.eql(u8, address, expected_bus) or !std.mem.eql(u8, std.mem.span(args[4]), expected_dir))
        return error.ExplicitFixtureRequired;
    const mode = std.mem.span(args[5]);
    if (!std.mem.eql(u8, mode, "--seed") and !std.mem.eql(u8, mode, "--reopen") and !std.mem.eql(u8, mode, "--locked"))
        return error.ExplicitFixtureRequired;
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    const dir = try std.Io.Dir.cwd().openDir(init.io, std.mem.span(args[4]), .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const app = try secure.create(App);
    defer secure.destroy(app);
    app.* = .{ .state = try model.StateType(wire).init(dir, init.io, init.gpa) };
    defer app.state.deinit();
    if (std.mem.eql(u8, mode, "--seed")) {
        try app.state.initialize(test_password);
        _ = try app.state.store.create(.{
            .label = "Synthetic private-bus fixture",
            .content_type = "text/plain",
            .value = "synthetic private-bus test value",
            .attributes = &.{.{ .name = "fixture", .value = "durable" }},
        });
    } else if (std.mem.eql(u8, mode, "--reopen")) {
        try app.state.unlock(test_password);
    }

    const display = try wl.Server.create();
    defer display.destroy();
    const conn = try C.open(secure, display.getEventLoop(), address);
    defer conn.destroy();
    conn.wipe_buffers = true;
    inline for (.{ "ReadAlias", "SearchItems", "Lock", "OpenSession", "GetSecrets", "Unlock", "CreateCollection", "SetAlias" }) |member|
        try conn.register(.{ .path = model.service_path, .interface = model.service_interface, .member = member, .owner = app, .callback = App.method });
    inline for (.{ model.service_path, model.collection_path, model.default_path }) |path|
        try conn.register(.{ .path = path, .interface = model.properties_interface, .member = "Get", .owner = app, .callback = App.method });
    inline for (.{ model.collection_path, model.default_path }) |path| {
        inline for (.{ "SearchItems", "CreateItem", "Delete" }) |member|
            try conn.register(.{ .path = path, .interface = model.collection_interface, .member = member, .owner = app, .callback = App.method });
    }

    _ = try conn.hello(app, App.hello);
    while (!app.failed and !conn.closed) try display.getEventLoop().dispatch(-1);
    if (app.failed or !app.named) return error.NameNotOwned;
}
