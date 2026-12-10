//! Optional session bus transport, owned by the video presentation thread.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const Connection = dbus.Connection;
// Failed initial connections stay dormant until an explicit player event.
// A periodic reconnect deadline would violate the player idle contract.

// libwayland exposes the aggregate event descriptor for embedding its loop.
extern "wayland-server" fn wl_event_loop_get_fd(loop: *wl.EventLoop) c_int;

pub const Transport = struct {
    server: ?*wl.Server = null,
    opener: dbus.Opener = .{},
    connection: ?*Connection = null,
    address: ?[]const u8 = null,
    ready: bool = false,
    attempted: bool = false,
    diagnostics: bool = false,

    pub fn init(self: *Transport, environ: std.process.Environ) void {
        self.diagnostics = environ.getPosix("REDIWM_TEST_MPRIS_POLL_DIAGNOSTICS") != null;
        self.address = environ.getPosix("DBUS_SESSION_BUS_ADDRESS");
        if (self.address == null) return;
        self.server = wl.Server.create() catch {
            self.address = null;
            return;
        };
    }

    pub fn deinit(self: *Transport) void {
        self.opener.cancel();
        if (self.connection) |conn| conn.destroy();
        if (self.server) |server| server.destroy();
        self.* = .{};
    }

    pub fn fd(self: *const Transport) c_int {
        const server = self.server orelse return -1;
        return wl_event_loop_get_fd(server.getEventLoop());
    }

    // Called outside dispatch; connection destruction is forbidden in callbacks.
    pub fn tick(self: *Transport) void {
        const server = self.server orelse return;
        if (self.connection) |conn| {
            if (!conn.closed) return;
            conn.destroy();
            self.connection = null;
            self.ready = false;
            self.attempted = true;
        }
        if (self.opener.callback != null or self.attempted) return;
        self.attempted = true;
        self.opener.start(std.heap.c_allocator, server.getEventLoop(), self.address.?, false, self, opened) catch return;
    }

    pub fn dispatch(self: *Transport) void {
        const server = self.server orelse return;
        // Do not tear down a loop during its own dispatch callback.
        server.getEventLoop().dispatch(0) catch {
            self.opener.cancel();
            if (self.connection) |conn| conn.close();
            self.attempted = true;
        };
    }

    fn opened(context: ?*anyopaque, result: anyerror!*Connection) void {
        const self: *Transport = @ptrCast(@alignCast(context.?));
        const conn = result catch return;
        self.connection = conn;
        _ = conn.hello(self, hello) catch {
            conn.close();
        };
    }

    fn hello(context: ?*anyopaque, conn: *Connection, result: Connection.Failure!dbus.wire.Message) void {
        const self: *Transport = @ptrCast(@alignCast(context.?));
        const msg = result catch {
            conn.close();
            return;
        };
        if (msg.kind != .method_return) {
            conn.close();
            return;
        }
        self.ready = true;
    }
};
