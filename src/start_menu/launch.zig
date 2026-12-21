// Desktop entry command line parsing and process launching.
//
// Complies with the Freedesktop.org Desktop Entry Specification for Exec keys:
// handles quoting, escaping, field code expansions (%f, %u, %c, %i, %k, %%),
// terminal wrapping, working directory, and environment setup.
const i18n = @import("i18n");
const std = @import("std");
const Allocator = std.mem.Allocator;

const applications = @import("applications.zig");
const AppEntry = applications.AppEntry;
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const events = @import("../ipc/events.zig");
const dbus = @import("dbus");
const wire = dbus.wire;
const log = std.log.scoped(.launch);
const app_scope = @import("../session/app_scope.zig");

pub const LaunchError = error{
    EmptyCommand,
    SpawnFailed,
    DbusUnavailable,
    DbusActivationFailed,
    EntryNoLongerAvailable,
};

const exec_parser = @import("exec.zig");
pub const fileArguments = exec_parser.fileArguments;
pub const parseExec = exec_parser.parseExec;
pub const parseExecUris = exec_parser.parseExecUris;
pub const fileUriPath = exec_parser.fileUriPath;

/// Builds the final argv with terminal emulator wrapping if required.
pub fn buildLaunchArgv(
    allocator: Allocator,
    entry: *const AppEntry,
    environ: std.process.Environ,
) ![]const []const u8 {
    return buildLaunchArgvUris(allocator, entry, environ, &.{}, null);
}

pub fn buildLaunchArgvUris(allocator: Allocator, entry: *const AppEntry, environ: std.process.Environ, uris: []const []const u8, terminal: ?*const AppEntry) ![]const []const u8 {
    const raw_argv = try parseExecUris(allocator, entry.exec, entry, uris);
    errdefer {
        for (raw_argv) |arg| allocator.free(arg);
        allocator.free(raw_argv);
    }

    if (raw_argv.len == 0) return error.EmptyCommand;

    if (!entry.terminal) {
        return raw_argv;
    }

    const prefix = try @import("../config_runtime/default_apps.zig").terminalPrefix(allocator, terminal, environ);
    defer allocator.free(prefix);
    errdefer for (prefix) |arg| allocator.free(arg);
    const result = try allocator.alloc([]const u8, prefix.len + raw_argv.len);
    @memcpy(result[0..prefix.len], prefix);
    @memcpy(result[prefix.len..], raw_argv);
    allocator.free(raw_argv);
    return result;
}

/// Spawns an application process.
pub fn launch(
    allocator: Allocator,
    server: *Server,
    entry: *const AppEntry,
) !void {
    try launchUris(allocator, server, entry, &.{});
    server.launcher_history.launched(server, entry.id);
}

pub fn launchUris(allocator: Allocator, server: *Server, entry: *const AppEntry, uris: []const []const u8) !void {
    if (uris.len > 128) return error.TooManyUris;
    for (uris) |uri| {
        if (uri.len > 8192 or std.mem.indexOfScalar(u8, uri, 0) != null or !std.unicode.utf8ValidateSlice(uri)) return error.InvalidUri;
        _ = std.Uri.parse(uri) catch return error.InvalidUri;
    }
    const snap = server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    if (snap.provisional) {
        return launchRevalidated(allocator, server, entry, uris);
    }
    return launchReady(allocator, server, entry, uris);
}

fn launchRevalidated(
    allocator: Allocator,
    server: *Server,
    entry: *const AppEntry,
    uris: []const []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const locale = applications.catalogLocale(i18n.resolve(server.config.region.language, server.environ));
    const parsed = (applications.readLauncher(a, server.io, entry.desktop_file_path, locale) catch
        return error.EntryNoLongerAvailable) orelse return error.EntryNoLongerAvailable;
    if (!parsed.visibleIn(server.environ.getPosix("XDG_CURRENT_DESKTOP"))) {
        return error.EntryNoLongerAvailable;
    }
    if (parsed.try_exec) |try_exec| {
        if (!applications.checkTryExec(try_exec, server.environ)) return error.EntryNoLongerAvailable;
    }
    const live = AppEntry.fromDesktop(entry.id, entry.desktop_file_path, parsed);
    return launchReady(allocator, server, &live, uris);
}

fn launchReady(
    allocator: Allocator,
    server: *Server,
    entry: *const AppEntry,
    uris: []const []const u8,
) !void {
    if (entry.dbus_activatable) {
        launchDbusActivatable(server, entry, uris) catch |err| {
            if (entry.exec.len == 0) return err;
            log.warn("D-Bus launch unavailable for {s}: {}; trying Exec", .{ entry.id, err });
            return launchExec(allocator, server, entry, uris);
        };
        return;
    }
    return launchExec(allocator, server, entry, uris);
}

fn launchExec(allocator: Allocator, server: *Server, entry: *const AppEntry, uris: []const []const u8) !void {
    if (entry.exec.len == 0) return error.EmptyCommand;

    const snapshot = server.start_menu_catalog.retainSnapshot();
    defer snapshot.release();
    const terminal = @import("../config_runtime/default_apps.zig").find(snapshot.entries, server.config.compositor.default_terminal);
    const argv = try buildLaunchArgvUris(allocator, entry, server.environ, uris, terminal);
    defer {
        for (argv) |arg| allocator.free(arg);
        allocator.free(argv);
    }
    var palette_arena = std.heap.ArenaAllocator.init(allocator);
    defer palette_arena.deinit();
    const themed_argv = try @import("config").terminal_theme.wrap(palette_arena.allocator(), server.io, argv, server.config.theme, server.config.compositor.terminal_opacity);

    const token = server.activation.createToken();
    const token_name = if (token) |activation| std.mem.span(activation.name()) else null;

    var placeholder: ?*Toplevel = null;
    if (server.config.compositor.placeholder_delay_ms > 0) {
        placeholder = Toplevel.createPlaceholder(server, entry, token_name) catch |err| blk: {
            log.warn("launchReady: could not create placeholder: {}", .{err});
            break :blk null;
        };
        if (token) |activation| {
            if (placeholder) |window| {
                activation.data = @as(*anyopaque, @ptrCast(window));
            }
        }
    }

    var env_map = try server.environ.createMap(allocator);
    defer env_map.deinit();
    try server.applyChildEnvWithToken(&env_map, token_name);

    // Set working directory if specified
    const cwd: std.process.Child.Cwd = if (entry.path) |path| (if (path.len > 0) .{ .path = path } else .inherit) else .inherit;

    const child = std.process.spawn(server.io, .{
        .argv = themed_argv,
        .environ_map = &env_map,
        .cwd = cwd,
    }) catch |err| {
        if (placeholder) |window| {
            window.destroyNow();
        }
        return err;
    };

    const child_pid: ?i32 = child.id;
    server.launch_feedback.begin(.{ .pid = child_pid orelse 0, .token = token_name, .desktop_id = entry.id, .startup_wm_class = entry.startup_wm_class });
    if (placeholder) |window| {
        if (child_pid) |pid| {
            window.backend.placeholder.setPid(window, pid);
        }
    }
    if (child_pid) |pid| {
        app_scope.place(server, pid, trimDesktopSuffix(entry.id));
        if (server.services) |services| services.trackChild(pid) catch {};
    }

    if (server.ipc) |ipc| {
        events.onLaunchStarted(ipc, entry.id, child_pid, if (placeholder) |window| window.id else null);
    }
}

/// Every request owns its entry/URIs across catalog reload and IPC arena release.
/// Its timer completes outside bus dispatch, including disconnect and teardown.
pub const Pending = struct {
    server: *Server,
    arena: std.heap.ArenaAllocator,
    entry: AppEntry,
    uris: []const []const u8,
    conn: *dbus.Connection,
    timer: ?*@import("wayland").server.wl.EventSource = null,
    token: ?[]const u8 = null,
    failed: bool = false,
    closing: bool = false,

    pub fn destroy(self: *Pending) void {
        self.closing = true;
        if (self.timer) |timer| timer.remove();
        self.conn.destroy();
        self.arena.deinit();
        @import("../main.zig").gpa.destroy(self);
    }

    fn finish(self: *Pending, failed: bool) void {
        if (self.closing) return;
        self.failed = failed;
        self.timer.?.timerUpdate(1) catch {};
    }

    fn hello(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Pending = @ptrCast(@alignCast(owner.?));
        if (self.closing) return;
        const response = result catch return self.finish(true);
        if (response.kind != .method_return) return self.finish(true);
        self.activate() catch self.finish(true);
    }

    fn activate(self: *Pending) !void {
        try activateApplication(self.arena.allocator(), self.conn, self.entry.id, self.uris, self.token, self, reply);
    }

    fn reply(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Pending = @ptrCast(@alignCast(owner.?));
        const message = result catch return self.finish(true);
        self.finish(message.kind != .method_return);
    }

    fn complete(self: *Pending) c_int {
        const server = self.server;
        for (server.pending_launches.items, 0..) |pending, i| {
            if (pending == self) {
                _ = server.pending_launches.swapRemove(i);
                break;
            }
        }
        defer self.destroy();
        if (self.failed) {
            if (self.token) |token| server.launch_feedback.endToken(token);
            log.warn("D-Bus activation failed for {s}; attempting Exec fallback", .{self.entry.id});
            launchExec(self.arena.allocator(), server, &self.entry, self.uris) catch |err| {
                log.err("could not launch {s}: {}", .{ self.entry.id, err });
                if (server.notifications) |manager| {
                    _ = manager.postNotification("RediWM", 0, "dialog-error", i18n.tr("Application could not be started"), self.entry.name, &.{}, 1, false, false, 8000, "", null) catch {};
                }
            };
        }
        return 0;
    }
};

fn launchDbusActivatable(server: *Server, entry: *const AppEntry, uris: []const []const u8) !void {
    // No host activation from a nested compositor. Isolated integration tests
    // explicitly opt into their private bus, as other session consumers do.
    const policy = @import("../session/activation.zig");
    if (!policy.shouldPublish(policy.viewFromEnviron(server.environ)) and
        !policy.isTruthy(server.environ.getPosix("REDIWM_FORCE_DBUS"))) return error.DbusUnavailable;
    if (server.pending_launches.items.len >= 32) return error.TooManyLaunches;
    const allocator = @import("../main.zig").gpa;
    const self = try allocator.create(Pending);
    errdefer allocator.destroy(self);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var owned = entry.*;
    inline for (@typeInfo(AppEntry).@"struct".field_names) |field_name| {
        if (@FieldType(AppEntry, field_name) == []const u8) @field(owned, field_name) = try a.dupe(u8, @field(entry, field_name));
        if (@FieldType(AppEntry, field_name) == ?[]const u8) {
            if (@field(entry, field_name)) |value| @field(owned, field_name) = try a.dupe(u8, value);
        }
    }
    const owned_uris = try a.alloc([]const u8, uris.len);
    for (uris, owned_uris) |uri, *target| target.* = try a.dupe(u8, uri);
    const conn = try dbus.Connection.openSession(allocator, server.wl_server.getEventLoop(), server.environ);
    errdefer conn.destroy();
    const token = server.activation.createToken();
    const token_name = if (token) |activation| try a.dupe(u8, std.mem.span(activation.name())) else null;
    self.* = .{ .server = server, .arena = arena, .entry = owned, .uris = owned_uris, .conn = conn, .token = token_name };
    self.timer = try server.wl_server.getEventLoop().addTimer(*Pending, Pending.complete, self);
    errdefer self.timer.?.remove();
    try server.pending_launches.append(allocator, self);
    errdefer _ = server.pending_launches.pop();
    _ = try conn.hello(self, Pending.hello);
    server.launch_feedback.begin(.{ .token = token_name, .desktop_id = owned.id, .startup_wm_class = owned.startup_wm_class });
    if (server.ipc) |ipc| events.onLaunchStarted(ipc, entry.id, null, null);
}

pub fn activateApplication(allocator: Allocator, conn: *dbus.Connection, id: []const u8, uris: []const []const u8, token: ?[]const u8, owner: ?*anyopaque, callback: dbus.Connection.Callback) !void {
    const name = trimDesktopSuffix(id);
    const path = try makeObjectPath(allocator, name);
    defer allocator.free(path);
    var body = wire.Writer{ .allocator = allocator };
    defer body.deinit();
    try writeActivationBody(&body, uris, token);
    _ = try conn.call(name, path, "org.freedesktop.Application", if (uris.len == 0) "Activate" else "Open", if (uris.len == 0) "a{sv}" else "asa{sv}", &body, owner, callback, 5000);
}

fn writeActivationBody(body: *wire.Writer, uris: []const []const u8, token: ?[]const u8) !void {
    if (uris.len != 0) {
        const list = try body.beginArray(4);
        for (uris) |uri| try body.string(uri);
        try body.endArray(list);
    }
    const dict = try body.beginArray(8);
    if (token) |value| {
        inline for (.{ "activation-token", "desktop-startup-id" }) |key| {
            try body.alignTo(8);
            try body.string(key);
            try body.variant("s");
            try body.string(value);
        }
    }
    try body.endArray(dict);
}

fn trimDesktopSuffix(id: []const u8) []const u8 {
    if (std.mem.endsWith(u8, id, ".desktop")) {
        return id[0 .. id.len - ".desktop".len];
    }
    return id;
}

fn makeObjectPath(allocator: Allocator, service_name: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, service_name.len + 1);
    out[0] = '/';
    for (service_name, 0..) |char, i| {
        out[i + 1] = switch (char) {
            '.' => '/',
            '-' => '_',
            else => char,
        };
    }
    return out;
}

test "buildLaunchArgv wraps terminal application" {
    const entry = AppEntry{
        .id = "top.desktop",
        .desktop_file_path = "/usr/share/applications/top.desktop",
        .name = "Top",
        .exec = "htop",
        .terminal = true,
    };
    const environ = std.process.Environ.empty;
    const argv = try buildLaunchArgv(std.testing.allocator, &entry, environ);
    defer {
        for (argv) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("rediwm-terminal", std.fs.path.basename(argv[0]));
    try std.testing.expectEqualStrings("-e", argv[1]);
    try std.testing.expectEqualStrings("htop", argv[2]);
}

test "application object path converts dashes and dots" {
    const path = try makeObjectPath(std.testing.allocator, "org.example.Photo-Viewer");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/org/example/Photo_Viewer", path);
}

test "application Activate and Open bodies carry activation platform data" {
    const a = std.testing.allocator;
    inline for (.{ false, true }) |open| {
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        try writeActivationBody(&body, if (open) &.{"file:///tmp/a%20b"} else &.{}, "token");
        var encoded = try wire.encode(a, .method_call, 0, 1, .{
            .path = "/org/example/App",
            .member = if (open) "Open" else "Activate",
            .signature = if (open) "asa{sv}" else "a{sv}",
        }, &body);
        defer encoded.deinit();
        var reader = (try wire.decode(encoded.bytes.items)).body;
        if (open) {
            var uris = try reader.array(4);
            try std.testing.expectEqualStrings("file:///tmp/a%20b", try uris.string());
            try uris.done();
        }
        var dict = try reader.array(8);
        inline for (.{ "activation-token", "desktop-startup-id" }) |key| {
            try dict.alignTo(8);
            try std.testing.expectEqualStrings(key, try dict.string());
            try std.testing.expectEqualStrings("s", try dict.signature());
            try std.testing.expectEqualStrings("token", try dict.string());
        }
        try dict.done();
        try reader.done();
    }
}
