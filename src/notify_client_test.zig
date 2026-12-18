//! A test notification daemon on a private session bus. Do not run directly
//! against a real session: the build target starts an isolated dbus-daemon.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const C = dbus.Connection;
const name = "org.freedesktop.Notifications";

const Daemon = struct {
    ready: bool = false,
    failed: bool = false,
    hold: bool = false,
    called: usize = 0,
    distinct_sources: u8 = 0,
    const object = "/org/freedesktop/Notifications";

    fn start(self: *Daemon, loop: *wl.EventLoop, environ: std.process.Environ) !*C {
        self.ready = false;
        const conn = try C.openSession(std.heap.c_allocator, loop, environ);
        errdefer conn.destroy();
        try conn.register(.{ .path = object, .interface = name, .member = "Notify", .owner = self, .callback = notified });
        _ = try conn.hello(self, hello);
        const deadline = dbus.connection.nowMs() + 4000;
        while (!self.ready and !self.failed and dbus.connection.nowMs() < deadline)
            try loop.dispatch(50);
        if (!self.ready or self.failed) return error.TestDaemonNotReady;
        return conn;
    }

    fn hello(ctx: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
        _ = result catch {
            self.failed = true;
            return;
        };
        _ = conn.requestName(name, 4, self, named) catch {
            self.failed = true;
        };
    }

    fn named(ctx: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
        var reply = result catch {
            self.failed = true;
            return;
        };
        self.ready = reply.kind == .method_return and (reply.body.uint32() catch 0) == 1;
        self.failed = !self.ready;
    }

    fn notified(ctx: ?*anyopaque, conn: *C, msg: wire.Message) !void {
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
        errdefer self.failed = true;
        if (!std.mem.eql(u8, msg.headers.signature, "susssasa{sv}i")) return error.BadSignature;
        var body = msg.body;
        const app = try body.string();
        if (try body.uint32() != 0) return error.BadReplacement;
        const icon = try body.string();
        const title = try body.string();
        const message = try body.string();
        const actions = try body.array(4);
        const hints = try body.array(8);
        if (actions.offset != actions.bytes.len or hints.offset != hints.bytes.len or
            try body.int(i32) != -1 or body.offset != body.bytes.len) return error.BadDefaults;
        if (std.mem.eql(u8, app, "Files") and std.mem.eql(u8, icon, "system-file-manager"))
            self.distinct_sources |= 1
        else if (std.mem.eql(u8, app, "Desktop") and icon.len == 0)
            self.distinct_sources |= 2
        else
            return error.BadAppOrIcon;
        if (!std.mem.eql(u8, title, "Test notification") or !std.mem.eql(u8, message, "body"))
            return error.NotificationTextWasNotOwned;
        self.called += 1;
        if (self.hold) return; // Force a timeout, without returning a false success.
        var response: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer response.deinit();
        try response.uint32(@intCast(self.called));
        try conn.reply(msg, "u", &response);
    }

    fn wait(self: *Daemon, loop: *wl.EventLoop, n: usize, ms: i64) !void {
        const deadline = dbus.connection.nowMs() + ms;
        while (self.called < n and !self.failed and dbus.connection.nowMs() < deadline)
            try loop.dispatch(50);
        if (self.failed or self.called != n) return error.UnexpectedNotificationCount;
    }
};

pub fn main(init: std.process.Init) !void {
    const environ = init.minimal.environ;
    if (environ.getPosix("REDIWM_PRIVATE_NOTIFY_TEST") == null) return error.PrivateBusRequired;
    const address = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.PrivateBusRequired;
    const argv = init.minimal.args.vector;
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--post")) {
        var client = dbus.NotifyClient.init(address);
        defer client.deinit();
        try client.enqueue("Files", "system-file-manager", "Native test notice", "One completed job");
        client.finish();
        return;
    }
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var daemon: Daemon = .{};
    var server: ?*C = try daemon.start(loop, environ);
    defer if (server) |conn| conn.destroy();
    var files = dbus.NotifyClient.init(address);
    defer files.deinit();
    var desktop = dbus.NotifyClient.init(address);
    defer desktop.deinit();

    // Separate owners can deliver independently and the caller's memory
    // is no longer needed after submit.
    var title = "Test notification".*;
    try files.enqueue("Files", "system-file-manager", &title, "body");
    title[0] = 'x';
    try desktop.enqueue("Desktop", "", "Test notification", "body");
    try daemon.wait(loop, 2, 4000);
    if (daemon.distinct_sources != 3) return error.ExpectedIndependentSources;

    server.?.destroy();
    server = null;
    server = try daemon.start(loop, environ);
    try files.enqueue("Files", "system-file-manager", "Test notification", "body");
    try daemon.wait(loop, 3, 4000);

    daemon.hold = true;
    try desktop.enqueue("Desktop", "", "Test notification", "body");
    try daemon.wait(loop, 4, 4000);
    // One outstanding Notify cannot free any queue slots until its timeout.
    for (0..8) |_| try desktop.enqueue("Desktop", "", "Test notification", "body");
    if (desktop.enqueue("Desktop", "", "Test notification", "body")) |_| {
        return error.UnboundedNotificationQueue;
    } else |err| {
        if (err != error.NotificationQueueFull) return err;
    }
    daemon.hold = false;
    // First request times out; only the eight distinct queued requests follow.
    try daemon.wait(loop, 12, 6500);
    const quiet = dbus.connection.nowMs() + 150;
    while (dbus.connection.nowMs() < quiet) try loop.dispatch(20);
    if (daemon.called != 12) return error.NotificationReplayed;

    // Cancellation/finish must not wait for a daemon that does not reply.
    daemon.hold = true;
    try files.enqueue("Files", "system-file-manager", "Test notification", "body");
    try daemon.wait(loop, 13, 4000);
    const since = dbus.connection.nowMs();
    files.finish();
    if (dbus.connection.nowMs() - since > 1000) return error.BlockingShutdown;
    files.deinit();
    std.debug.print("PASS: native Notify ownership, daemon restart, bounded queue, no replay, bounded shutdown\n", .{});
}
