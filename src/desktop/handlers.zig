//! Desktop Open With and MIME launch policy. Discovery and launch run on
//! the desktop worker. Resolve the selected ID again before spawning.
const std = @import("std");
const apps = @import("../start_menu/applications.zig");
const mime = @import("../mime_db.zig");
const handlers = @import("../mime_handlers.zig");
const associations = @import("../files/associations.zig");
const launch = @import("../start_menu/launch.zig");
const defaults = @import("../config_runtime/default_apps.zig");
const Worker = @import("watcher.zig").Worker;
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const A = std.mem.Allocator;

pub fn discover(worker: *Worker, paths: []const []const u8) !associations.Applications {
    return associations.Applications.discover(std.heap.c_allocator, worker.io, worker.environ, paths, "");
}

const Activation = struct {
    a: A,
    id: []const u8,
    uris: []const []const u8,
    done: bool = false,
    success: bool = false,

    fn hello(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self: *Activation = @ptrCast(@alignCast(ptr.?));
        _ = result catch {
            self.done = true;
            return;
        };
        launch.activateApplication(self.a, conn, self.id, self.uris, null, self, reply) catch {
            self.done = true;
        };
    }
    fn reply(ptr: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
        const self: *Activation = @ptrCast(@alignCast(ptr.?));
        self.done = true;
        const message = result catch return;
        self.success = message.kind == .method_return;
    }
    fn open(self: *Activation, env: std.process.Environ) !bool {
        const loop = try wl.EventLoop.create();
        defer loop.destroy();
        const conn = try dbus.Connection.openSession(self.a, loop, env);
        defer conn.destroy();
        _ = try conn.hello(self, hello);
        while (!self.done and !conn.closed) try loop.dispatch(-1);
        return self.success;
    }
};

pub const Started = struct {
    pid: i32 = 0,
    name: []const u8 = "",
};

pub fn open(worker: *Worker, a: A, app: *const apps.AppEntry, paths: []const []const u8, started: *Started) !void {
    started.name = std.fs.path.stem(app.id);
    const uris = try a.alloc([]const u8, paths.len);
    for (paths, 0..) |path, i| uris[i] = try @import("../files/clipboard.zig").encodeLocalUri(a, path);
    if (app.dbus_activatable) {
        var activation = Activation{ .a = a, .id = app.id, .uris = uris };
        if (activation.open(worker.environ) catch false) return;
    }
    const terminal = if (app.terminal) blk: {
        const prefs = defaults.load(a, worker.io, worker.environ);
        const entries = (try apps.scanAll(a, worker.io, worker.environ)).entries;
        break :blk defaults.find(entries, prefs.terminal);
    } else null;
    const fields = launch.fileArguments(app.exec);
    const single = fields == .single;
    var index: usize = 0;
    while (index < uris.len) {
        const end = if (single) index + 1 else uris.len;
        const parsed = try launch.buildLaunchArgvUris(a, app, worker.environ, uris[index..end], terminal);
        const argv = if (fields != .none) parsed else blk: {
            const args = try a.alloc([]const u8, parsed.len + paths.len);
            @memcpy(args[0..parsed.len], parsed);
            for (paths, parsed.len..) |path, i| args[i] = path;
            break :blk args;
        };
        const dir = app.path orelse "";
        var child = try std.process.spawn(worker.io, .{
            .argv = argv,
            .cwd = if (dir.len > 0) .{ .path = dir } else .inherit,
            .environ_map = &worker.child_env,
        });
        const pid = child.id orelse return error.SpawnFailed;
        worker.adoptStarted(pid, started.name) catch |err| {
            child.kill(worker.io);
            return err;
        };
        started.pid = pid;
        index = end;
    }
}

pub fn chosen(worker: *Worker, a: A, intent: associations.LaunchIntent, started: *Started) !void {
    const catalog = try handlers.Catalog.load(a, worker.io, worker.environ);
    const handler = catalog.entries.getPtr(intent.id) orelse return error.ApplicationUnavailable;
    try open(worker, a, &handler.app, intent.paths, started);
    if (intent.remember) handlers.save(worker.io, intent.id, &.{intent.content_type}) catch return error.DefaultFailed;
}

pub fn preferred(worker: *Worker, a: A, path: []const u8) !handlers.Choices {
    const catalog = try handlers.Catalog.load(a, worker.io, worker.environ);
    return catalog.handlers(a, worker.io, worker.environ, mime.guess(path));
}
