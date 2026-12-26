//! Open local files with an installed native desktop entry. The host owns
//! spawned PID tracking, terminal preferences and child environment.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const apps = @import("applications.zig");
const exec = @import("exec.zig");
const request = @import("activation_request.zig");
const clipboard = @import("../files/clipboard.zig");
const A = std.mem.Allocator;

pub const Host = struct {
    io: std.Io,
    environ: std.process.Environ,
    child_env: ?*const std.process.Environ.Map = null,
    context: ?*anyopaque,
    adopt: *const fn (?*anyopaque, std.posix.pid_t, []const u8) anyerror!void,
    terminal_prefix: ?*const fn (A, std.Io, std.process.Environ) anyerror![]const []const u8 = null,
    ignore_stdin: bool = false,
};

pub const Started = struct {
    pid: std.posix.pid_t = 0,
    name: []const u8 = "",
};

const Activation = struct {
    const Outcome = enum { unavailable, accepted, uncertain };
    a: A,
    id: []const u8,
    uris: []const []const u8,
    opener: dbus.Opener = .{},
    conn: ?*dbus.Connection = null,
    deadline: i64 = 0,
    sent: bool = false,
    done: bool = false,
    outcome: Outcome = .unavailable,

    fn from(ptr: ?*anyopaque) *Activation {
        return @ptrCast(@alignCast(ptr.?));
    }
    fn opened(ptr: ?*anyopaque, result: anyerror!*dbus.Connection) void {
        const self = from(ptr);
        self.conn = result catch {
            self.done = true;
            return;
        };
        _ = self.conn.?.hello(self, hello) catch {
            self.done = true;
            return;
        };
    }
    fn hello(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self = from(ptr);
        const msg = result catch {
            self.done = true;
            return;
        };
        const left = self.deadline - dbus.connection.nowMs();
        if (msg.kind != .method_return or left <= 0) {
            self.done = true;
            return;
        }
        request.activateWithTimeout(self.a, conn, self.id, self.uris, null, self, reply, @intCast(left)) catch {
            self.done = true;
            return;
        };
        self.sent = true;
    }
    fn reply(ptr: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self = from(ptr);
        self.done = true;
        self.outcome = if (result) |msg| switch (msg.kind) {
            .method_return => .accepted,
            .error_reply => .unavailable,
            else => .uncertain,
        } else |_| .uncertain;
    }
    fn open(self: *Activation, env: std.process.Environ) Outcome {
        const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return .unavailable;
        const loop = wl.EventLoop.create() catch return .unavailable;
        defer loop.destroy();
        defer {
            self.opener.cancel();
            if (self.conn) |conn| conn.destroy();
        }
        self.deadline = dbus.connection.nowMs() + 5000;
        self.opener.start(self.a, loop, address, false, self, opened) catch return .unavailable;
        while (!self.done) {
            const remaining = self.deadline - dbus.connection.nowMs();
            if (remaining <= 0) break;
            loop.dispatch(@intCast(@min(remaining, 5000))) catch break;
        }
        // A submitted request with no definite response may already have
        // opened the files. Do not also launch an executable in that case.
        return if (self.done) self.outcome else if (self.sent) .uncertain else .unavailable;
    }
};

/// Return false only when the application rejected or could not receive the request.
pub fn activate(a: A, env: std.process.Environ, id: []const u8, uris: []const []const u8) !bool {
    var activation: Activation = .{ .a = a, .id = id, .uris = uris };
    return switch (activation.open(env)) {
        .accepted => true,
        .unavailable => false,
        .uncertain => error.ActivationUncertain,
    };
}

pub fn open(host: Host, a: A, app: *const apps.AppEntry, paths: []const []const u8, started: *Started) !void {
    if (paths.len == 0) return error.InvalidPaths;
    started.name = std.fs.path.stem(app.id);
    const uris = try a.alloc([]const u8, paths.len);
    for (paths, 0..) |path, index| {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        uris[index] = try clipboard.encodeLocalUri(a, path);
    }
    if (app.dbus_activatable) {
        if (try activate(a, host.environ, app.id, uris)) return;
    }
    const terminal = if (app.terminal)
        try (host.terminal_prefix orelse return error.TerminalUnavailable)(a, host.io, host.environ)
    else
        &.{};
    const fields = exec.fileArguments(app.exec);
    const single = fields == .single;
    var index: usize = 0;
    while (index < uris.len) {
        const end = if (single) index + 1 else uris.len;
        const parsed = try exec.parseExecUris(a, app.exec, app, uris[index..end]);
        if (parsed.len == 0) return error.EmptyCommand;
        const extra = if (fields == .none) paths else &.{};
        const argv = try a.alloc([]const u8, terminal.len + parsed.len + extra.len);
        @memcpy(argv[0..terminal.len], terminal);
        @memcpy(argv[terminal.len..][0..parsed.len], parsed);
        @memcpy(argv[terminal.len + parsed.len ..], extra);
        const dir = app.path orelse "";
        var child = try std.process.spawn(host.io, .{
            .argv = argv,
            .cwd = if (dir.len > 0) .{ .path = dir } else .inherit,
            .environ_map = host.child_env,
            .stdin = if (host.ignore_stdin) .ignore else .inherit,
        });
        const pid = child.id orelse return error.SpawnFailed;
        host.adopt(host.context, pid, started.name) catch |err| {
            child.kill(host.io);
            return err;
        };
        started.pid = pid;
        index = end;
    }
}

test {
    _ = request;
}
