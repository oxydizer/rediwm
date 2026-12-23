//! Default compositor adapter for the shared Files transfer subscriber.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const core = @import("client_core.zig");
const Model = @import("model.zig").Model;

pub const Control = core.Control;
pub const Client = core.For(Server, Hooks);

const Hooks = struct {
    pub const allocator = @import("../main.zig").gpa;

    pub fn display(server: *Server) ?[]const u8 {
        return server.wl_server_socket_name;
    }
    pub fn runtime(_: *Server) ?[]const u8 {
        return if (std.c.getenv("XDG_RUNTIME_DIR")) |dir| std.mem.span(dir) else null;
    }
    pub fn loop(server: *Server) *wl.EventLoop {
        return server.wl_server.getEventLoop();
    }
    pub fn activationToken(server: *Server) ?[]const u8 {
        const token = server.activation.createToken() orelse return null;
        token.data = @ptrCast(&server.activation);
        return std.mem.span(token.name());
    }
    pub fn openFallback(server: *Server, path: []const u8) void {
        @import("../config_runtime/actions.zig").spawnArgv(server, &.{ "rediwm-files", path });
    }
    pub fn changed(server: *Server, model: *const Model) void {
        @import("hooks.zig").changed(server, model);
    }
};
