//! Clint service discovery and startup policy. The client is the one Settings uses for
//! its Services page (`systemd.zig`), made at the first query: nobody asks
//! systemd anything before that, nor once the queries have stopped for a while.
const std = @import("std");
const Client = @import("systemd.zig").Client;
const Host = @import("native_desktop.zig").Host;
const protocol = @import("ipc/protocol.zig");

fn get(self: *Host) !*Client {
    if (self.system_services) |client| if (client.lost()) stop(self);
    if (self.system_services == null) self.system_services = Client.connect(.{
        .context = self,
        .io = self.io,
        .loop = self.loop,
        .env = self.env,
        .shown = shown,
        .changed = changed,
    }) catch return error.ServicesUnavailable;
    return self.system_services.?;
}

pub fn query(self: *Host, a: std.mem.Allocator) !protocol.Response {
    return @import("ipc/service_state.zig").answer(try get(self), a);
}

pub fn setMode(self: *Host, change: @FieldType(protocol.Action, "set_service_mode")) !protocol.Response {
    const client = try get(self);
    try client.setMode(change.service, change.mode);
    return .{ .ok = .{ .service_mode = .{ .service = change.service, .mode = change.mode } } };
}

pub fn stop(self: *Host) void {
    if (self.system_services) |client| client.destroy();
    self.system_services = null;
}

/// Settings has a client of its own for its page.
fn shown(_: *anyopaque) bool {
    return false;
}

/// systemd came or went.
fn changed(context: *anyopaque) void {
    @import("native_settings.zig").changed(Host.from(context));
}
