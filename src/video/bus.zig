//! Optional session bus transport, owned by the video presentation thread.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const Connection = dbus.Connection;
const log = std.log.scoped(.video_mpris);
// Failed initial connections stay dormant until an explicit player event.
// A periodic reconnect deadline would violate the player idle contract.

// Use a private Wayland server event loop for the shared D-Bus transport.
// Its aggregate descriptor lets the video client poll bus I/O and deadlines
// without a separate thread or a periodic wakeup. No display socket is added.
extern "wayland-server" fn wl_event_loop_get_fd(loop: *wl.EventLoop) c_int;

pub const Transport = struct {
    server: ?*wl.Server = null,
    opener: dbus.Opener = .{},
    connection: ?*Connection = null,
    address: ?[]const u8 = null,
    ready: bool = false,
    attempted: bool = false,

    pub fn init(self: *Transport, environ: std.process.Environ) void {
        self.address = environ.getPosix("DBUS_SESSION_BUS_ADDRESS");
        if (self.address == null) return;
        self.server = wl.Server.create() catch |err| {
            log.warn("MPRIS event loop unavailable: {}", .{err});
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
    pub fn tick(self: *Transport, activity: bool) void {
        const server = self.server orelse return;
        if (self.connection) |conn| {
            if (!conn.closed) return;
            conn.destroy();
            self.connection = null;
            self.ready = false;
            self.attempted = true;
        }
        if (self.opener.callback != null) return;
        if (activity) self.attempted = false;
        if (self.attempted) return;
        self.attempted = true;
        self.opener.start(std.heap.c_allocator, server.getEventLoop(), self.address.?, false, self, opened) catch |err| {
            log.warn("MPRIS connection submission failed: {}", .{err});
        };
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
        const conn = result catch |err| {
            log.warn("MPRIS connection failed: {}", .{err});
            return;
        };
        self.connection = conn;
        _ = conn.hello(self, hello) catch |err| {
            log.warn("MPRIS Hello submission failed: {}", .{err});
            conn.close();
        };
    }

    fn hello(context: ?*anyopaque, conn: *Connection, result: Connection.Failure!dbus.wire.Message) void {
        const self: *Transport = @ptrCast(@alignCast(context.?));
        const msg = result catch |err| {
            log.warn("MPRIS Hello failed: {}", .{err});
            conn.close();
            return;
        };
        // Shared dispatch matches the pending reply serial and validates the
        // Hello signature, unique name and complete body before completion.
        if (msg.kind != .method_return or conn.unique_name == null) {
            conn.close();
            return;
        }
        self.ready = true;
    }
};
