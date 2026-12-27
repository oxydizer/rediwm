//! Native portal backend: the application color-scheme preference, and the
//! file dialogs that both compositors share (`file_chooser.zig`). The same
//! connection answers "show in folder" (`file_manager_service.zig`).
//! Independent from the notifications UI and never writes a foreign setting.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const protocol = @import("settings_portal_protocol.zig");
const watch = @import("platform").watch;
const config = @import("config");
const chooser = @import("file_chooser.zig");
const file_manager = @import("file_manager_service.zig");
const a = std.heap.c_allocator;
const log = std.log.scoped(.native_settings_portal);

pub const Service = struct {
    const Disk = @import("../config_runtime/disk_lane.zig").For(Service);
    opener: dbus.Opener = .{},
    conn: ?*dbus.Connection = null,
    owned: bool = false,
    chooser_host: ?chooser.Host = null,
    folder_host: ?file_manager.Host = null,
    file_chooser: ?*chooser.Manager = null,
    scheme: protocol.ColorScheme = .prefer_light,
    disk: ?*Disk = null,
    watcher: ?watch.Watcher = null,
    source: ?*wl.EventSource = null,
    path: ?[]const u8 = null,
    env: std.process.Environ = .empty,
    inflight: bool = false,
    dirty: bool = false,

    /// The caller proves supervised, managed, primary local login before
    /// opening a session bus. In particular REDIWM_FORCE_DBUS is not authority.
    pub fn start(self: *Service, verified: bool, loop: *wl.EventLoop, io: std.Io, env: std.process.Environ, dark: bool, chooser_host: ?chooser.Host, folder_host: ?file_manager.Host) !void {
        if (!verified) return;
        const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
        self.scheme = protocol.colorScheme(dark);
        self.env = env;
        self.chooser_host = chooser_host;
        self.folder_host = folder_host;
        try self.opener.start(a, loop, address, false, self, opened);
        // A watch failure must not prevent serving the initial preference.
        self.startWatching(loop, io) catch |err|
            log.warn("config watch unavailable: {t}", .{err});
    }

    pub fn deinit(self: *Service) void {
        if (self.source) |source| source.remove();
        if (self.watcher) |*watcher| watcher.deinit();
        if (self.disk) |disk| disk.destroy();
        if (self.path) |path| a.free(path);
        self.opener.cancel();
        // Before the connection: it ends the dialogs that are still open.
        if (self.conn) |conn| conn.on_disconnect = null;
        if (self.file_chooser) |manager| manager.destroy();
        if (self.conn) |conn| conn.destroy();
        self.* = .{};
    }

    fn opened(context: ?*anyopaque, result: anyerror!*dbus.Connection) void {
        const self: *Service = @ptrCast(@alignCast(context.?));
        const conn = result catch |err| {
            log.warn("session bus unavailable: {t}", .{err});
            return;
        };
        self.conn = conn;
        // As much as one request of the file dialog may carry.
        conn.incoming_limit = 1 << 20;
        conn.register(.{ .path = protocol.object_path, .interface = protocol.interface, .member = "Read", .owner = self, .callback = read }) catch return conn.close();
        conn.register(.{ .path = protocol.object_path, .interface = protocol.interface, .member = "ReadAll", .owner = self, .callback = readAll }) catch return conn.close();
        // The preference is served even if the dialogs cannot be.
        if (self.chooser_host) |host| self.file_chooser = chooser.Manager.create(host, conn) catch |err| blk: {
            log.warn("file dialogs unavailable: {t}", .{err});
            break :blk null;
        };
        if (self.folder_host) |*host| file_manager.register(conn, host) catch |err| {
            log.warn("showing files in their folder is unavailable: {t}", .{err});
            self.folder_host = null;
        };
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        _ = conn.hello(self, hello) catch return conn.close();
    }

    fn disconnected(context: ?*anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.owned = false;
        if (self.file_chooser) |manager| manager.connectionLost();
    }

    fn hello(context: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const msg = result catch return conn.close();
        if (msg.kind != .method_return) return conn.close();
        const self: *Service = @ptrCast(@alignCast(context.?));
        if (self.file_chooser) |manager| manager.start();
        // DO_NOT_QUEUE: never replace another session's backend.
        _ = conn.requestName(protocol.bus_name, 4, context, nameAcquired) catch return conn.close();
    }

    fn nameAcquired(context: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self: *Service = @ptrCast(@alignCast(context.?));
        var msg = result catch return conn.close();
        if (msg.kind != .method_return) return conn.close();
        const code = msg.body.uint32() catch return conn.close();
        if (code != 1 and code != 4) {
            log.warn("Settings portal name already owned (code {d})", .{code});
            return conn.close();
        }
        self.owned = true;
        if (self.folder_host != null) file_manager.requestName(conn, .keep);
        log.info("acquired {s}", .{protocol.bus_name});
    }

    fn read(context: ?*anyopaque, conn: *dbus.Connection, request: dbus.wire.Message) anyerror!void {
        const self: *Service = @ptrCast(@alignCast(context orelse return error.NoOwner));
        if (!std.mem.eql(u8, request.headers.signature, "ss")) return error.BadSignature;
        var args = request.body;
        const namespace = try args.string();
        const key = try args.string();
        try args.done();
        if (!protocol.isColorScheme(namespace, key)) return conn.replyError(request, protocol.not_found_error, "Requested setting not found");
        var body: dbus.wire.Writer = .{ .allocator = conn.allocator };
        defer body.deinit();
        try protocol.writeColorScheme(&body, self.scheme);
        try conn.reply(request, "v", &body);
    }

    fn readAll(context: ?*anyopaque, conn: *dbus.Connection, request: dbus.wire.Message) anyerror!void {
        const self: *Service = @ptrCast(@alignCast(context orelse return error.NoOwner));
        if (!std.mem.eql(u8, request.headers.signature, "as")) return error.BadSignature;
        var args = request.body;
        const patterns = try args.array(4);
        try args.done();
        var body: dbus.wire.Writer = .{ .allocator = conn.allocator };
        defer body.deinit();
        // Leave keys not owned by this native service to the other backend.
        try protocol.writeReadAll(&body, patterns, self.scheme, null, null);
        try conn.reply(request, "a{sa{sv}}", &body);
    }

    pub fn update(self: *Service, dark: bool) void {
        const scheme = protocol.colorScheme(dark);
        if (self.scheme == scheme) return;
        self.scheme = scheme;
        if (!self.owned) return;
        const conn = self.conn orelse return;
        var body: dbus.wire.Writer = .{ .allocator = conn.allocator };
        defer body.deinit();
        protocol.writeSettingChanged(&body, scheme) catch return;
        conn.signal(protocol.object_path, protocol.interface, "SettingChanged", "ssv", &body) catch |err|
            log.warn("SettingChanged failed: {t}", .{err});
    }

    fn startWatching(self: *Service, loop: *wl.EventLoop, io: std.Io) !void {
        const path = try config.path.resolvePath(self.env, a);
        errdefer a.free(path);
        var watcher = try watch.Watcher.init();
        errdefer watcher.deinit();
        // Match classic policy: never reload while an editor is writing.
        _ = watcher.add(std.fs.path.dirname(path) orelse ".", .{ .written = true, .moved_to = true }) orelse return error.WatchUnavailable;
        const disk = try Disk.createWith(self, io, loop);
        errdefer disk.destroy();
        const source = try loop.addFd(*Service, watcher.fd, .{ .readable = true }, watchReady, self);
        self.path = path;
        self.watcher = watcher;
        self.disk = disk;
        self.source = source;
        // Close the initial load/watch setup race.
        self.reload();
    }

    const Pending = struct {
        basename: []const u8,
        reload: bool = false,
        fn event(self: *Pending, ev: watch.Event) void {
            if (ev.flags.overflow) {
                self.reload = true;
                return;
            }
            if (!std.mem.eql(u8, ev.name, self.basename)) return;
            if (ev.flags.matches(.{ .written = true, .moved_to = true })) self.reload = true;
        }
    };

    fn watchReady(_: c_int, _: wl.EventMask, self: *Service) c_int {
        var pending: Pending = .{ .basename = std.fs.path.basename(self.path orelse return 0) };
        self.watcher.?.drain(&pending, Pending.event) catch {
            if (self.source) |source| source.remove();
            self.source = null;
            self.watcher.?.deinit();
            self.watcher = null;
            return 0;
        };
        if (pending.reload) self.reload();
        return 0;
    }

    fn reload(self: *Service) void {
        if (self.inflight) {
            self.dirty = true;
            return;
        }
        const disk = self.disk orelse return;
        const path = a.dupe(u8, self.path orelse return) catch return;
        disk.submit(Reload, .{ .path = path, .env = self.env }) catch {
            a.free(path);
            return;
        };
        self.inflight = true;
    }

    const Reload = struct {
        path: []const u8,
        env: std.process.Environ,
        dark: ?bool = null,

        pub fn run(self: *Reload, io: std.Io) void {
            // Reject a vanished or failed config instead of silently resetting
            // the live preference. Only one read job can be active.
            std.Io.Dir.cwd().access(io, self.path, .{}) catch return;
            var loaded = config.loader.load(self.path, a, io, self.env) catch return;
            defer loaded.deinit();
            self.dark = loaded.compositor.dark_mode;
        }

        pub fn complete(self: *Reload, service: *Service) void {
            service.inflight = false;
            if (service.dirty) {
                service.dirty = false;
                service.reload();
                return;
            }
            if (self.dark) |dark| service.update(dark);
        }

        pub fn deinit(self: *Reload) void {
            a.free(self.path);
        }
    };
};

test "native settings portal rejects unverified sessions and deduplicates the scheme" {
    var service: Service = .{};
    defer service.deinit();
    // The false guard must return before opening a real bus or touching I/O.
    try service.start(false, undefined, undefined, .empty, true, null, null);
    try std.testing.expect(service.conn == null and service.watcher == null);
    try std.testing.expectEqual(protocol.ColorScheme.prefer_light, service.scheme);
    service.update(true);
    try std.testing.expectEqual(protocol.ColorScheme.prefer_dark, service.scheme);
    service.update(true);
    try std.testing.expectEqual(protocol.ColorScheme.prefer_dark, service.scheme);
    service.update(false);
    try std.testing.expectEqual(protocol.ColorScheme.prefer_light, service.scheme);
}

test "native settings portal keeps no folder callback after a failed registration" {
    const t = std.testing;
    var conn: dbus.Connection = .{ .allocator = t.allocator, .fd = -1 };
    defer conn.handlers.deinit(t.allocator);
    var other: Service = .{};
    // The second of the three methods is taken.
    try conn.register(.{ .path = file_manager.object_path, .interface = file_manager.bus_name, .member = "ShowItems", .owner = &other, .callback = Service.read });
    const host: file_manager.Host = .{ .context = &other, .available = undefined, .open = undefined };
    try t.expectError(error.DuplicateHandler, file_manager.register(&conn, &host));
    try t.expectEqual(@as(usize, 1), conn.handlers.items.len);
    try t.expect(conn.handlers.items[0].owner == @as(?*anyopaque, &other));
}

// Test-only entry point; no production CLI or bypass of the Host login gate.
// The noninstalled harness creates a fresh D-Bus daemon and isolated config.
pub fn fixtureMain(init: std.process.Init) u8 {
    const env = init.minimal.environ;
    if (!std.mem.eql(u8, env.getPosix("REDIWM_NATIVE_SETTINGS_PORTAL_PRIVATE_TEST") orelse "", "1")) return 2;
    const path = env.getPosix("REDIWM_CONFIG") orelse return 2;
    const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return 2;
    const directory = std.fs.path.dirname(path) orelse return 2;
    // The fixture must only ever use the daemon created beside its config.
    var expected: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = std.fmt.bufPrint(&expected, "unix:path={s}/bus,", .{directory}) catch return 2;
    if (!std.mem.startsWith(u8, address, prefix) or std.mem.indexOfScalar(u8, address, ';') != null) return 2;
    var config_value = config.loader.load(path, a, init.io, env) catch return 2;
    defer config_value.deinit();
    const display = wl.Server.create() catch return 1;
    defer display.destroy();
    const loop = display.getEventLoop();
    var service: Service = .{};
    defer service.deinit();
    var fixture: Fixture = .{ .env = env };
    service.start(true, loop, init.io, env, config_value.compositor.dark_mode, .{
        .context = &fixture,
        .io = init.io,
        .loop = loop,
        .available = Fixture.available,
        .environment = Fixture.environment,
    }, .{ .context = &fixture, .available = Fixture.available, .open = Fixture.open }) catch return 1;
    const source = loop.addFd(*Fixture, 0, .{ .readable = true }, Fixture.input, &fixture) catch return 1;
    defer source.remove();
    while (!fixture.stop) loop.dispatch(-1) catch return 1;
    return 0;
}

/// Each byte on stdin locks or unlocks; its end stops the fixture.
const Fixture = struct {
    env: std.process.Environ,
    locked: bool = false,
    stop: bool = false,

    fn available(context: *anyopaque) bool {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return !self.locked;
    }

    fn environment(context: *anyopaque) !std.process.Environ.Map {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return self.env.createMap(a);
    }

    /// One line for each folder: its path, then the selected items.
    fn open(_: *anyopaque, folder: []const u8, items: []const []const u8) void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(a);
        line.print(a, "shown {s}", .{folder}) catch return;
        for (items) |item| line.print(a, "|{s}", .{item}) catch return;
        line.append(a, '\n') catch return;
        _ = std.posix.system.write(1, line.items.ptr, line.items.len);
    }

    fn input(fd: c_int, _: wl.EventMask, self: *Fixture) c_int {
        var byte: [1]u8 = undefined;
        if (std.posix.system.read(fd, &byte, 1) == 1) self.locked = !self.locked else self.stop = true;
        return 0;
    }
};
