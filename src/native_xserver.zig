//! The desktop owns one Xwayland process. Only its launched applications
//! receive the allocated display and the session-private Xauthority path.
const std = @import("std");
const c = @import("c");
const native = @import("c_native");
const Child = @import("session/child.zig");
const Worker = @import("desktop/watcher.zig").Worker;
const wl = @import("wayland").server.wl;
const XServer = @This();
const a = std.heap.c_allocator;

launch: native.struct_xserver_launch = .{},
child: ?*Child = null,

pub fn start(self: *XServer, worker: *Worker, loop: *wl.EventLoop, io: std.Io, sockets: [*c]c_int) !void {
    var env = try worker.cloneChildEnv();
    defer env.deinit();
    _ = env.swapRemove("WAYLAND_DISPLAY");
    try env.put("WAYLAND_SOCKET", std.fmt.comptimePrint("{d}", .{native.XSERVER_WAYLAND_FD}));
    const block = try env.createPosixBlock(a, .{});
    defer block.deinit(a);
    const cookie = try std.heap.page_allocator.create([native.XSERVER_COOKIE_SIZE]u8);
    defer std.heap.page_allocator.destroy(cookie);
    if (c.mlock(cookie, cookie.len) != 0) return error.SecretStorageUnavailable;
    defer {
        std.crypto.secureZero(u8, cookie);
        _ = c.munlock(cookie, cookie.len);
    }
    try io.randomSecure(cookie);
    const pid = native.desktop_spawn_xserver(&self.launch, cookie, @ptrCast(block.slice.ptr));
    if (pid < 0) return error.XwaylandStartFailed;
    errdefer {
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        _ = @import("platform").child.reap(pid);
        for ([_]c_int{ self.launch.wayland, self.launch.wm, self.launch.ready }) |fd| _ = std.posix.system.close(fd);
        native.desktop_close_authority(&self.launch);
    }
    self.child = try Child.watch(a, loop, pid, self, exited);
    sockets[0] = self.launch.wayland;
    sockets[1] = self.launch.wm;
    sockets[2] = self.launch.ready;
}

fn exited(owner: ?*anyopaque, _: *Child, _: ?u32) void {
    const self: *XServer = @ptrCast(@alignCast(owner.?));
    self.child = null;
}

pub fn publish(self: *XServer, worker: *Worker, number: [*c]const u8) !void {
    var env = try worker.cloneChildEnv();
    errdefer env.deinit();
    if (number != null) {
        if (!native.desktop_scope_authority(&self.launch, number)) return error.XauthorityFailed;
        var text: [32]u8 = undefined;
        try env.put("DISPLAY", try std.fmt.bufPrint(&text, ":{s}", .{std.mem.span(number)}));
        try env.put("XAUTHORITY", std.mem.span(self.launch.authority));
    } else {
        _ = env.swapRemove("DISPLAY");
        _ = env.swapRemove("XAUTHORITY");
        native.desktop_close_authority(&self.launch);
    }
    worker.updateChildEnv(env);
}

pub fn deinit(self: *XServer) void {
    if (self.child) |child| {
        child.signal(.TERM);
        child.detach();
    }
    native.desktop_close_authority(&self.launch);
}
