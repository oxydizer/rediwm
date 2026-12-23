//! The desktop owns one Xwayland process. Only its launched applications
//! receive the allocated display and the session-private Xauthority path.
const std = @import("std");
const c = @import("c");
const Launch = @import("native_xserver_launch.zig");
const Child = @import("session/child.zig");
const Worker = @import("desktop/watcher.zig").Worker;
const wl = @import("wayland").server.wl;
const XServer = @This();
const a = std.heap.c_allocator;

launch: Launch = .{},
child: ?*Child = null,

pub fn start(self: *XServer, worker: *Worker, loop: *wl.EventLoop, io: std.Io, sockets: [*c]c_int) !void {
    var env = try worker.cloneChildEnv();
    defer env.deinit();
    _ = env.swapRemove("WAYLAND_DISPLAY");
    try env.put("WAYLAND_SOCKET", std.fmt.comptimePrint("{d}", .{Launch.wayland_fd}));
    const block = try env.createPosixBlock(a, .{});
    defer block.deinit(a);
    const cookie = try std.heap.page_allocator.create([Launch.cookie_size]u8);
    defer std.heap.page_allocator.destroy(cookie);
    if (c.mlock(cookie, cookie.len) != 0) return error.SecretStorageUnavailable;
    defer {
        std.crypto.secureZero(u8, cookie);
        _ = c.munlock(cookie, cookie.len);
    }
    try io.randomSecure(cookie);
    const pid = try self.launch.spawn(cookie, block.slice.ptr);
    errdefer {
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        _ = @import("platform").child.reap(pid);
        for ([_]c_int{ self.launch.wayland, self.launch.wm, self.launch.ready }) |fd| _ = std.posix.system.close(fd);
        self.launch.closeAuthority();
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
        try self.launch.scopeAuthority(number);
        var text: [32]u8 = undefined;
        try env.put("DISPLAY", try std.fmt.bufPrint(&text, ":{s}", .{std.mem.span(number)}));
        try env.put("XAUTHORITY", std.mem.span(self.launch.authority.?));
    } else {
        _ = env.swapRemove("DISPLAY");
        _ = env.swapRemove("XAUTHORITY");
        self.launch.closeAuthority();
    }
    worker.updateChildEnv(env);
}

pub fn deinit(self: *XServer) void {
    if (self.child) |child| {
        child.signal(.TERM);
        child.detach();
    }
    self.launch.closeAuthority();
}
