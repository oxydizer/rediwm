//! Keep live-only requests behind earlier disk-backed requests for the same
//! setting. Unrelated live requests never wait for storage.
const std = @import("std");
const Server = @import("../Server.zig");
const jobs = @import("save_jobs.zig");
const allocator = std.heap.c_allocator;

pub const Key = enum { desktop_mode, gap, wallpaper, accent, night_light, floating_apps };

pub const State = struct {
    counts: std.EnumArray(Key, u8) = .initFill(0),
    /// Immediate taskbar/shortcut choices override older queued mode changes.
    mode_choice: u64 = 0,

    fn track(self: *State, key: Key) void {
        self.counts.getPtr(key).* += 1;
    }

    fn finish(self: *State, key: Key) void {
        self.counts.getPtr(key).* -= 1;
    }
};

pub fn save(
    server: *Server,
    comptime key: Key,
    comptime save_fn: anytype,
    args: anytype,
    options: jobs.Options,
    context: anytype,
    comptime on_done: fn (*Server, @TypeOf(context), anyerror!void) void,
) !void {
    const Done = struct {
        fn call(owner: *Server, data: @TypeOf(context), result: anyerror!void) void {
            owner.setting_order.finish(key);
            on_done(owner, data, result);
        }
    };
    try jobs.queueWith(server, save_fn, args, options, context, Done.call);
    server.setting_order.track(key);
}

/// Return true only when an earlier job for this setting is pending. The
/// later mutation and its reply run on the event loop after that job.
pub fn deferIfPending(
    server: *Server,
    comptime key: Key,
    context: anytype,
    comptime apply: fn (*Server, @TypeOf(context)) anyerror!void,
    reply: ?jobs.Reply,
) !bool {
    if (server.setting_order.counts.get(key) == 0) return false;
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    const Local = struct {
        arena: std.heap.ArenaAllocator,
        context: @TypeOf(context),
        reply: ?jobs.Reply,

        pub fn run(_: *@This(), _: std.Io) void {}
        pub fn complete(task: *@This(), owner: *Server) void {
            owner.setting_order.finish(key);
            const result = if (mayApply(owner, task.reply)) |_| apply(owner, task.context) else |err| err;
            if (task.reply) |target| {
                target.send(owner, result);
            } else {
                result catch |err| std.log.scoped(.config).warn("apply live {s}: {s}", .{ @tagName(key), @errorName(err) });
            }
        }
        pub fn deinit(task: *@This()) void {
            task.arena.deinit();
        }
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    try disk.submit(Local, .{
        .arena = arena,
        .context = try jobs.copy(a, context),
        .reply = if (reply) |target| try jobs.Reply.capture(a, target.client_id, target.request_id) else null,
    });
    server.setting_order.track(key);
    return true;
}

// A live-only action that has not run yet does not cross a lock transition
// or survive loss of its originating IPC permission. A disconnected peer
// never receives a result and cannot later be confused with a reused fd.
fn mayApply(server: *Server, reply: ?jobs.Reply) !void {
    if (server.locker != null or server.greeter_mode) return error.SessionLocked;
    const target = reply orelse return;
    const ipc = server.ipc orelse return error.ClientDisconnected;
    const client = ipc.findClientById(target.client_id) orelse return error.ClientDisconnected;
    if (client.sandbox) |sandbox| {
        if (!server.config.sandboxAllowGroups(sandbox.app_id, sandbox.engine).contains(.ipc))
            return error.PermissionDenied;
    }
}

pub fn ignore(_: *Server, _: void, _: anyerror!void) void {}
