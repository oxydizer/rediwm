//! Best-effort application scope placement before the terminal child execs.
//! A bounded native D-Bus transaction replaces the previous GIO dependency.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const request = @import("session/scope_request.zig");
const a = std.heap.c_allocator;
const timeout_ms: i64 = 1500;

const Placement = struct {
    opener: dbus.Opener = .{},
    conn: ?*dbus.Connection = null,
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
        const name = std.fmt.bufPrint(&name_buf, "app-rediwm-files-terminal-{d}.scope", .{self.pid}) catch {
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

    fn run(address: []const u8, pid: i32) !void {
        const loop = try wl.EventLoop.create();
        defer loop.destroy();
        var self: Placement = .{ .pid = pid, .deadline = dbus.connection.nowMs() + timeout_ms };
        defer {
            self.opener.cancel();
            if (self.conn) |conn| conn.destroy();
        }
        try self.opener.start(a, loop, address, false, &self, opened);
        while (!self.done) {
            const remaining = self.deadline - dbus.connection.nowMs();
            if (remaining <= 0) break;
            try loop.dispatch(@intCast(@min(remaining, timeout_ms)));
        }
    }
};

export fn rediwm_terminal_place_scope() void {
    const environ: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const address = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
    Placement.run(address, std.c.getpid()) catch {};
}

test {
    _ = request;
}
