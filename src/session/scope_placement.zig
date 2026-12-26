//! Best-effort: puts this process in a systemd scope of its own, before it does
//! anything else. One bounded D-Bus transaction; whatever fails, the process goes on.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const request = @import("scope_request.zig");
const a = std.heap.c_allocator;
const timeout_ms: i64 = 1500;

const Placement = struct {
    opener: dbus.Opener = .{},
    conn: ?*dbus.Connection = null,
    app: []const u8,
    pid: i32,
    deadline: i64,
    done: bool = false,

    fn from(ptr: ?*anyopaque) *Placement {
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
        const message = result catch {
            self.done = true;
            return;
        };
        const remaining = self.deadline - dbus.connection.nowMs();
        if (message.kind != .method_return or remaining <= 0) {
            self.done = true;
            return;
        }
        var name_buf: [96]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "app-rediwm-{s}-{d}.scope", .{ self.app, self.pid }) catch {
            self.done = true;
            return;
        };
        var body: dbus.wire.Writer = .{ .allocator = a };
        defer body.deinit();
        request.writeStart(&body, name, self.pid, null) catch {
            self.done = true;
            return;
        };
        _ = conn.callWithFlags(request.destination, request.path, request.interface, request.member, request.signature, &body, self, completed, @intCast(remaining), dbus.wire.flag_no_auto_start) catch {
            self.done = true;
            return;
        };
    }

    fn completed(ptr: ?*anyopaque, _: *dbus.Connection, _: dbus.Connection.Failure!dbus.wire.Message) void {
        from(ptr).done = true;
    }
};

/// The scope is `app-rediwm-APP-PID.scope`. Waits at most 1.5 s.
pub fn place(address: []const u8, app: []const u8, pid: i32) !void {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var self: Placement = .{ .app = app, .pid = pid, .deadline = dbus.connection.nowMs() + timeout_ms };
    defer {
        self.opener.cancel();
        if (self.conn) |conn| conn.destroy();
    }
    try self.opener.start(a, loop, address, false, &self, Placement.opened);
    while (!self.done) {
        const remaining = self.deadline - dbus.connection.nowMs();
        if (remaining <= 0) break;
        try loop.dispatch(@intCast(@min(remaining, timeout_ms)));
    }
}
