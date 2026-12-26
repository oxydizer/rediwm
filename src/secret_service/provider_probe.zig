//! One-shot async provider discovery. All calls go to org.freedesktop.DBus;
//! no Secret Service connection, item read, activation or ownership change.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const discovery = @import("provider_discovery.zig");
const wire = dbus.wire;
const Connection = dbus.Connection;
const bus_name = dbus.connection.bus_name;
const bus_path = dbus.connection.bus_path;

pub const Probe = struct {
    allocator: std.mem.Allocator = undefined,
    opener: dbus.Opener = .{},
    connection: ?*Connection = null,
    status: discovery.Status = .idle,
    activatable: bool = false,
    service_name: []const u8 = discovery.service_name,
    owner: ?*anyopaque = null,
    changed: ?*const fn (?*anyopaque) void = null,

    pub fn start(self: *Probe, allocator: std.mem.Allocator, loop: *wl.EventLoop, address: ?[]const u8, owner: ?*anyopaque, changed: *const fn (?*anyopaque) void) void {
        self.startNamed(allocator, loop, address, discovery.service_name, owner, changed);
    }

    /// The trusted startup fixture selects its own fixed name. No D-Bus or
    /// environment value supplies this name.
    pub fn startNamed(self: *Probe, allocator: std.mem.Allocator, loop: *wl.EventLoop, address: ?[]const u8, comptime name: []const u8, owner: ?*anyopaque, changed: *const fn (?*anyopaque) void) void {
        self.cancel();
        self.service_name = name;
        self.allocator = allocator;
        self.owner = owner;
        self.changed = changed;
        self.status = .checking;
        self.opener.start(allocator, loop, address orelse {
            self.finish(.unavailable);
            return;
        }, false, self, opened) catch {
            self.finish(.unavailable);
            return;
        };
    }

    /// Call outside a bus callback. Cancellation never notifies a retired UI.
    pub fn cancel(self: *Probe) void {
        self.status = .idle;
        self.changed = null;
        self.owner = null;
        self.opener.cancel();
        if (self.connection) |conn| conn.destroy();
        self.connection = null;
        self.activatable = false;
    }

    fn finish(self: *Probe, status: discovery.Status) void {
        if (self.status != .checking) return;
        self.status = status;
        // close is safe inside a callback; storage is destroyed by cancel.
        if (self.connection) |conn| conn.close();
        if (self.changed) |changed| changed(self.owner);
    }

    fn opened(raw: ?*anyopaque, result: anyerror!*Connection) void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        const conn = result catch {
            self.finish(.unavailable);
            return;
        };
        self.connection = conn;
        _ = conn.hello(self, hello) catch {
            self.finish(.unavailable);
            return;
        };
    }

    fn hello(raw: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        if (self.status != .checking) return;
        const msg = result catch {
            self.finish(.unavailable);
            return;
        };
        if (msg.kind != .method_return) return self.finish(.unavailable);
        // Query activation files first, then the actual current owner.
        const body: wire.Writer = .{ .allocator = self.allocator };
        _ = conn.callWithFlags(bus_name, bus_path, bus_name, "ListActivatableNames", "", &body, self, activation, 5000, wire.flag_no_auto_start) catch {
            self.finish(.unavailable);
            return;
        };
    }

    fn activation(raw: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        if (self.status != .checking) return;
        const msg = result catch return self.finish(.unavailable);
        self.activatable = discovery.isNameActivatable(msg, self.service_name) catch return self.finish(.unavailable);
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(self.service_name) catch return self.finish(.unavailable);
        _ = conn.callWithFlags(bus_name, bus_path, bus_name, "NameHasOwner", "s", &body, self, ownerReply, 5000, wire.flag_no_auto_start) catch {
            self.finish(.unavailable);
            return;
        };
    }

    fn ownerReply(raw: ?*anyopaque, _: *Connection, result: Connection.Failure!wire.Message) void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        if (self.status != .checking) return;
        const msg = result catch return self.finish(.unavailable);
        const found = discovery.hasOwner(msg) catch return self.finish(.unavailable);
        self.finish(discovery.classify(found, self.activatable));
    }
};
