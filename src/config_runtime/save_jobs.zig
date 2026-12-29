//! Owned edits for the compositor's configuration lane. The worker saves and
//! optionally loads the resulting config. Only the main thread applies it.
const std = @import("std");
const service_host = @import("../service_host.zig");
const Server = service_host.Server;
const protocol = @import("../ipc/protocol.zig");
const watcher = @import("watcher.zig");
const loader = @import("config").loader;
const log = std.log.scoped(.config);
const allocator = std.heap.c_allocator;

pub const Reply = struct {
    client_id: u64,
    request_id: ?protocol.RequestId,

    pub fn capture(a: std.mem.Allocator, client_id: u64, request_id: ?protocol.RequestId) !Reply {
        return ownReply(a, .{ .client_id = client_id, .request_id = request_id });
    }

    pub fn send(self: Reply, server: *Server, result: anyerror!void) void {
        sendReply(server, self, result);
    }
};

pub const Options = struct {
    reload: bool = false,
    path: ?[]const u8 = null,
    done: ?*const fn (*Server, anyerror!void) void = null,
    reply: ?Reply = null,
};

pub fn queue(server: *Server, comptime save_fn: anytype, args: anytype, options: Options) !void {
    return queueWith(server, save_fn, args, options, {}, ignore);
}

pub fn queueWithCompletion(server: *Server, comptime save_fn: anytype, args: anytype, options: Options, comptime done: fn (*Server, @TypeOf(args), anyerror!void) void) !void {
    return queueWith(server, save_fn, args, options, args, done);
}

fn ignore(_: *Server, _: void, _: anyerror!void) void {}

pub fn queueWith(
    server: *Server,
    comptime save_fn: anytype,
    args: anytype,
    options: Options,
    context: anytype,
    comptime on_done: fn (*Server, @TypeOf(context), anyerror!void) void,
) !void {
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    const path = options.path orelse server.config.path;
    if (path.len == 0) return error.NoConfigPath;
    const Edit = struct {
        pub const finish_on_shutdown = true;
        arena: std.heap.ArenaAllocator,
        path: []const u8,
        config_path: []const u8,
        environ: std.process.Environ,
        args: @TypeOf(args),
        options: Options,
        context: @TypeOf(context),
        result: anyerror!void = error.NotFinished,
        loaded: ?loader.Config = null,

        pub fn run(self: *@This(), io: std.Io) void {
            @call(.auto, save_fn, .{ allocator, io, self.path } ++ self.args) catch |err| {
                self.result = err;
                return;
            };
            if (self.options.reload) {
                self.loaded = loader.load(self.config_path, allocator, io, self.environ) catch |err| {
                    self.result = err;
                    return;
                };
            }
            self.result = {};
        }

        pub fn complete(self: *@This(), owner: *Server) void {
            if (self.loaded) |loaded| {
                self.loaded = null;
                watcher.applyLoadedConfig(owner, loaded);
            }
            if (self.result) |_| {} else |err| {
                log.warn("could not save config: {s}", .{@errorName(err)});
                owner.settingsChanged();
            }
            on_done(owner, self.context, self.result);
            if (self.options.done) |done| done(owner, self.result);
            if (self.options.reply) |reply| sendReply(owner, reply, self.result);
        }

        pub fn deinit(self: *@This()) void {
            if (self.loaded) |*config| config.deinit();
            self.arena.deinit();
        }
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var owned_options = options;
    owned_options.path = null;
    if (owned_options.reply) |*reply| reply.* = try ownReply(a, reply.*);
    try disk.submit(Edit, .{
        .arena = arena,
        .path = try a.dupe(u8, path),
        .config_path = try a.dupe(u8, server.config.path),
        .environ = server.environ,
        .args = try copy(a, args),
        .options = owned_options,
        .context = try copy(a, context),
    });
}

/// Own text IDs; IPC's parse arena dies before the reply is produced.
pub fn ownReply(a: std.mem.Allocator, reply: Reply) !Reply {
    return .{ .client_id = reply.client_id, .request_id = if (reply.request_id) |id| switch (id) {
        .integer => id,
        .string => |text| .{ .string = try a.dupe(u8, text) },
    } else null };
}

pub fn sendReply(server: *Server, reply: Reply, result: anyerror!void) void {
    sendResponse(server, reply, if (result) |_| .{ .ok = .handled } else |err| .{ .err = @errorName(err) });
}

/// The session may have locked, or the caller lost its allowance, since it asked.
pub fn sendResponse(server: *Server, reply: Reply, answer: protocol.Response) void {
    // Only the compositor answers IPC clients.
    if (service_host.in_settings) return;
    const ipc = server.ipc orelse return;
    const client = ipc.findClientById(reply.client_id) orelse return;
    var response = answer;
    if (server.locker != null) response = .{ .err = "SessionLocked" };
    if (client.sandbox) |sandbox| {
        if (!server.config.sandboxAllowGroups(sandbox.app_id, sandbox.engine).contains(.ipc))
            response = .{ .err = "PermissionDenied" };
    }
    const writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = ipc.allocator };
    protocol.stringifyResponseWithId(reply.request_id, response, writer) catch return;
    client.updateFdInterest() catch {};
}

pub fn copy(a: std.mem.Allocator, value: anytype) !@TypeOf(value) {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => blk: {
                if (p.sentinel() != null) @compileError("copy a config job sentinel slice explicitly");
                const values = try a.alloc(p.child, value.len);
                for (value, values) |from, *to| to.* = try copy(a, from);
                break :blk values;
            },
            .one => if (@typeInfo(p.child) == .array) blk: {
                const owned = try a.create(p.child);
                owned.* = try copy(a, value.*);
                break :blk owned;
            } else @compileError("config jobs cannot borrow pointers"),
            else => @compileError("config jobs take bounded slices, not raw pointers"),
        },
        .@"struct" => |info| blk: {
            var owned = value;
            inline for (info.field_names, info.field_attrs) |name, attr| {
                if (!attr.@"comptime") @field(owned, name) = try copy(a, @field(value, name));
            }
            break :blk owned;
        },
        .array => blk: {
            var owned = value;
            for (value, &owned) |from, *to| to.* = try copy(a, from);
            break :blk owned;
        },
        .optional => if (value) |payload| try copy(a, payload) else null,
        .@"union" => |info| blk: {
            inline for (info.field_names) |name| {
                if (std.meta.activeTag(value) == @field(info.tag_type.?, name))
                    break :blk @unionInit(T, name, try copy(a, @field(value, name)));
            }
            unreachable;
        },
        else => value,
    };
}
