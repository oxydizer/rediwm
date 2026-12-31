//! Manual UDisks requests and isolated theme installations. Each owner
//! carries a stable peer ID and a copy of the request ID until completion.
const std = @import("std");
const wl = @import("wayland").server.wl;
const volumes = @import("storage/volumes.zig");
const theme = @import("config_runtime/theme_process.zig");
const Host = @import("native_desktop.zig").Host;
const Caller = @import("ipc/native_server.zig").Caller;
const protocol = @import("ipc/protocol.zig");
const a = std.heap.c_allocator;

fn reply(host: *Host, caller: Caller, response: protocol.Response) void {
    const ipc = host.ipc orelse return;
    const client = ipc.find(caller.client) orelse return;
    client.finishJob(caller.request, response);
}

pub const Storage = struct {
    host: *Host,
    monitor: volumes.Monitor,
    source: *wl.EventSource,
    caller: Caller,

    pub fn destroy(self: *Storage) void {
        self.host.storage_job = null;
        self.source.remove();
        self.monitor.stop();
        if (self.caller.request) |id| id.free(a);
        a.destroy(self);
    }

    fn ready(_: c_int, _: wl.EventMask, self: *Storage) c_int {
        self.monitor.clearWake();
        if (self.monitor.takeRecords()) |records| volumes.freeRecords(records);
        const result = self.monitor.nextResult() orelse return 0;
        defer self.destroy();
        reply(self.host, self.caller, .{ .ok = .{ .storage_result = .{
            .object = volumes.resultId(&result),
            .unmount = result.unmount != 0,
            .ok = result.ok != 0,
            .path = volumes.resultPath(&result),
            .code = volumes.text(&result.code),
        } } });
        return 0;
    }
};

pub fn storage(context: *anyopaque, caller: Caller, object: []const u8, unmount: bool) !void {
    const host = Host.from(context);
    if (host.storage_job != null) return error.StorageBusy;
    if (volumes.disabled(host.env)) return error.StorageServiceUnavailable;
    const job = try a.create(Storage);
    errdefer a.destroy(job);
    const owned = try caller.own(a);
    errdefer if (owned.request) |id| id.free(a);
    const monitor = volumes.Monitor.start() orelse return error.StorageServiceUnavailable;
    errdefer monitor.stop();
    const source = try host.loop.addFd(*Storage, monitor.wakeFd(), .{ .readable = true }, Storage.ready, job);
    errdefer source.remove();
    job.* = .{ .host = host, .monitor = monitor, .source = source, .caller = owned };
    const accepted = if (unmount) monitor.tryUnmount(object) else monitor.tryMount(object);
    if (!accepted) return error.StorageRequestRefused;
    host.storage_job = job;
}

const Install = struct {
    caller: Caller,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    args: []const []const u8,
    result: anyerror!std.process.RunResult = error.NotFinished,

    pub fn run(self: *Install, io: std.Io) void {
        self.result = theme.run(self.arena.allocator(), io, &self.env, self.args);
    }

    pub fn complete(self: *Install, host: *Host) void {
        host.theme_pending = false;
        const result = self.result catch |err| return reply(host, self.caller, .{ .err = @errorName(err) });
        if (result.term != .exited or result.term.exited != 0)
            return reply(host, self.caller, .{ .err = if (result.stderr.len == 0) "ThemeInstallFailed" else result.stderr });
        const id = std.mem.trim(u8, result.stdout, " \r\n");
        if (host.preferences) |*prefs| {
            if (std.mem.eql(u8, id, prefs.theme_base) or (id.len != 0 and std.mem.eql(u8, id, prefs.theme_missing)))
                @import("native_config_reload.zig").request(host, .theme);
        }
        reply(host, self.caller, .{ .ok = .{ .theme_job = .{ .id = id, .message = "Theme saved." } } });
    }

    pub fn deinit(self: *Install) void {
        self.env.deinit();
        self.arena.deinit();
    }
};

pub fn install(host: *Host, caller: Caller, args: @FieldType(protocol.Action, "theme_install")) !void {
    if (host.theme_pending) return error.ThemeJobBusy;
    try host.ensureCaptureDisk();
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const mem = arena.allocator();
    const argv = try theme.command(mem, host.io, if (args.replace) &.{ "install", args.path, "--replace" } else &.{ "install", args.path });
    const owned = try caller.own(mem);
    var env = try host.env.createMap(a);
    errdefer env.deinit();
    try host.capture_disk.?.submit(Install, .{ .arena = arena, .env = env, .caller = owned, .args = argv });
    host.theme_pending = true;
}
