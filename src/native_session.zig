//! Settings and child environment established before native desktop workers start.
const std = @import("std");
const config = @import("config");
const i18n = @import("i18n");
const a = std.heap.c_allocator;
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const policy = @import("session/autostart_policy.zig");
const notifications = @import("notifications/dbus_handlers.zig");
const Worker = @import("desktop/watcher.zig").Worker;

pub fn loadPreferences(env: std.process.Environ, io: std.Io) ?config.loader.Config {
    const path = config.path.resolvePath(env, a) catch return null;
    defer a.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return config.loader.load(path, a, io, env) catch null;
}

fn region(prefs: ?*const config.loader.Config) config.loader.RegionConfig {
    return if (prefs) |loaded| loaded.region else .{};
}

pub fn applyRegion(env: std.process.Environ, prefs: ?*const config.loader.Config) void {
    const selected = region(prefs);
    _ = i18n.setLanguage(i18n.chosen(selected.language, env), &@import("ui").text.canDraw);
    if (selected.timezone.len != 0) {
        @import("config_runtime/region.zig").applyTimezone(a, selected.timezone, env.getPosix("TZ")) catch |err|
            std.log.warn("native desktop timezone: {t}", .{err});
    }
}

pub const CursorSelection = struct {
    name: []const u8,
    size: u32,
};

/// `default` and an empty name follow `XCURSOR_THEME`, then the Xcursor default.
pub fn cursorChoice(env: std.process.Environ, theme: []const u8, size: u32) CursorSelection {
    const inherited = env.getPosix("XCURSOR_THEME") orelse "default";
    const name = if (theme.len == 0 or std.mem.eql(u8, theme, "default")) inherited else theme;
    return .{ .name = if (name.len == 0) "default" else name, .size = size };
}

/// Use the same selection for compositor-owned, client-rendered and X11 cursors.
pub fn cursorSelection(env: std.process.Environ, prefs: ?*const config.loader.Config) CursorSelection {
    const input = if (prefs) |loaded| loaded.input else config.loader.InputConfig{};
    return cursorChoice(env, input.cursor_theme, input.cursor_size);
}

pub fn childEnvironment(env: std.process.Environ, prefs: ?*const config.loader.Config, socket: []const u8, managed: bool, app_scopes: bool) !std.process.Environ.Map {
    return childEnvironmentUsing(env, prefs, socket, managed, app_scopes, cursorSelection(env, prefs));
}

pub fn childEnvironmentUsing(env: std.process.Environ, prefs: ?*const config.loader.Config, socket: []const u8, managed: bool, app_scopes: bool, cursor: CursorSelection) !std.process.Environ.Map {
    var child = try env.createMap(a);
    errdefer child.deinit();
    try @import("child_env.zig").apply(&child, .{
        .wayland_display = socket,
        .region = region(prefs),
        .input_method = if (managed and prefs != null) prefs.?.input_method.env else .none,
        .app_scopes = app_scopes,
        .cursor_theme = cursor.name,
        .cursor_size = cursor.size,
        .cursor_path = @import("cursor_theme.zig").childSearchPath(),
    });
    _ = child.swapRemove("REDIWM_SOCKET");
    _ = child.swapRemove("REDIWM_NATIVE_BENCH_FD");
    _ = child.swapRemove("REDIWM_NATIVE_BENCH_PID");
    @import("session/native_launch.zig").clearSelectors(&child);
    return child;
}

/// The desktop owns the worker until after deinit.
pub const Clients = struct {
    gate: policy.Gate = .{},
    opener: dbus.Opener = .{},
    connection: ?*dbus.Connection = null,
    worker: ?*Worker = null,
    daemon: []const u8 = "",

    /// Called only after the supervisor acknowledges display publication.
    pub fn start(self: *Clients, verified: bool, prefs: ?*const config.loader.Config, worker: *Worker, loop: *wl.EventLoop, env: std.process.Environ) void {
        if (!verified or self.gate.launched) return;
        self.worker = worker;
        // The preferences can be replaced before the bus answers.
        self.daemon = if (prefs) |value| a.dupe(u8, value.notifications.daemon) catch "" else "";
        policy.dispatch(&self.gate, verified, true, if (prefs) |value| value.autostart else &.{}, self.daemon, config.loader.isDesktopClient, worker, enqueue);
        // The ordinary autostart list filters this command to avoid duplicates.
        if (self.daemon.len == 0) return;
        const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
        self.opener.start(a, loop, address, false, self, opened) catch |err|
            std.log.warn("notification daemon bus unavailable: {t}", .{err});
    }

    pub fn deinit(self: *Clients) void {
        self.worker = null;
        self.opener.cancel();
        if (self.connection) |conn| conn.destroy();
        a.free(self.daemon);
        self.daemon = "";
    }

    fn enqueue(context: *anyopaque, kind: policy.Launch, command: []const u8) void {
        const worker: *Worker = @ptrCast(@alignCast(context));
        if (!worker.launchShortcut(if (kind == .restore_alarms) .restore_alarms else .shell, command, 0))
            std.log.warn("could not queue native session client", .{});
    }

    fn opened(context: ?*anyopaque, result: anyerror!*dbus.Connection) void {
        const self: *Clients = @ptrCast(@alignCast(context.?));
        const conn = result catch return;
        self.connection = conn;
        _ = conn.hello(self, hello) catch conn.close();
    }

    fn hello(context: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const message = result catch return conn.close();
        if (message.kind != .method_return) return conn.close();
        notifications.queryOwner(a, conn, context.?, ownerReply) catch conn.close();
    }

    fn ownerReply(context: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self: *Clients = @ptrCast(@alignCast(context.?));
        defer conn.close();
        const worker = self.worker orelse return;
        if (notifications.unowned(result)) enqueue(worker, .shell, self.daemon);
    }
};

test "native autostart children inherit region and scope policy" {
    var prefs = try config.loader.parse(std.testing.allocator,
        \\[region]
        \\timezone = "Pacific/Auckland"
        \\language = "de_DE.UTF-8"
        \\formats = "en_NZ.UTF-8"
    , "config.toml");
    defer prefs.deinit();
    var env = try childEnvironment(.empty, &prefs, "native-child", true, true);
    defer env.deinit();
    try std.testing.expectEqualStrings("native-child", env.get("WAYLAND_DISPLAY").?);
    try std.testing.expectEqualStrings("Pacific/Auckland", env.get("TZ").?);
    try std.testing.expectEqualStrings("de_DE.UTF-8", env.get("LC_MESSAGES").?);
    try std.testing.expectEqualStrings("en_NZ.UTF-8", env.get("LC_TIME").?);
    try std.testing.expectEqualStrings("1", env.get("REDIWM_APP_SCOPES").?);
}

test "native children use the same explicit handed cursor theme and size as the desktop" {
    var prefs = try config.loader.parse(std.testing.allocator,
        \\[input]
        \\cursor_theme = "phinger-cursors-dark-left"
        \\cursor_size = 48
    , "config.toml");
    defer prefs.deinit();
    const cursor = cursorSelection(.empty, &prefs);
    var child = try childEnvironment(.empty, &prefs, "native-child", true, true);
    defer child.deinit();
    try std.testing.expectEqualStrings("phinger-cursors-dark-left", cursor.name);
    try std.testing.expectEqual(@as(u32, 48), cursor.size);
    try std.testing.expectEqualStrings(cursor.name, child.get("XCURSOR_THEME").?);
    try std.testing.expectEqualStrings("48", child.get("XCURSOR_SIZE").?);
}
