//! On-demand desktop event sounds. No connection, thread or timer at idle.
//! Uses installed stereo sound themes and paplay; never invokes a shell.
const std = @import("std");
const Server = @import("../Server.zig");
const protocol = @import("../ipc/protocol.zig");
const catalog = @import("sound_catalog.zig");
pub const events = catalog.events;

fn context(server: *Server) catalog.Context {
    return .{ .io = server.io, .environ = server.environ, .prefs = &server.config.compositor };
}

pub fn inspect(server: *Server, a: std.mem.Allocator) !protocol.SoundsResult {
    return catalog.inspect(context(server), a);
}

pub fn play(server: *Server, a: std.mem.Allocator, event: []const u8) !?std.posix.pid_t {
    const args = try catalog.playbackArgs(context(server), a, event);
    const manager = server.services orelse return error.SoundPlayerUnavailable;
    var env = try server.environ.createMap(a);
    defer env.deinit();
    try server.applyChildEnv(&env);
    var child = try std.process.spawn(server.io, .{
        .argv = args,
        .environ_map = &env,
    });
    errdefer child.kill(server.io);
    if (child.id) |pid| try manager.trackChild(pid);
    return child.id;
}
