//! Desktop Open With and MIME launch policy. Discovery and launch run on
//! the desktop worker. Resolve the selected ID again before spawning.
const std = @import("std");
const apps = @import("../start_menu/applications.zig");
const mime = @import("../mime_db.zig");
const handlers = @import("../mime_handlers.zig");
const associations = @import("../files/associations.zig");
const native_open = @import("../start_menu/open_files.zig");
const defaults = @import("../config_runtime/default_apps.zig");
const Worker = @import("watcher.zig").Worker;
const A = std.mem.Allocator;

pub fn discover(worker: *Worker, paths: []const []const u8) !associations.Applications {
    return associations.Applications.discover(std.heap.c_allocator, worker.io, worker.environ, paths, "");
}

pub const Started = native_open.Started;

fn adopt(context: ?*anyopaque, pid: std.posix.pid_t, name: []const u8) !void {
    const worker: *Worker = @ptrCast(@alignCast(context.?));
    try worker.adoptStarted(pid, name);
}

pub fn open(worker: *Worker, a: A, app: *const apps.AppEntry, paths: []const []const u8, started: *Started) !void {
    try native_open.open(.{
        .io = worker.io,
        .environ = worker.environ,
        .child_env = &worker.child_env,
        .context = worker,
        .adopt = adopt,
        .terminal_prefix = defaults.resolveTerminalPrefix,
    }, a, app, paths, started);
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
