//! `get_services` on Clint, read only. The client is the one Settings uses for
//! its Services page (`systemd.zig`), made at the first query: nobody asks
//! systemd anything before that, nor once the queries have stopped for a while.
const std = @import("std");
const Client = @import("systemd.zig").Client;
const Host = @import("native_desktop.zig").Host;
const protocol = @import("ipc/protocol.zig");

pub fn query(self: *Host, a: std.mem.Allocator) !protocol.Response {
    if (self.services) |client| if (client.lost()) stop(self);
    if (self.services == null) self.services = Client.connect(.{
        .context = self,
        .io = self.io,
        .loop = self.loop,
        .env = self.env,
        .shown = shown,
        .changed = changed,
    }) catch return error.ServicesUnavailable;
    return @import("ipc/service_state.zig").answer(self.services.?, a);
}

pub fn stop(self: *Host) void {
    if (self.services) |client| client.destroy();
    self.services = null;
}

/// Settings has a client of its own for its page.
fn shown(_: *anyopaque) bool {
    return false;
}

/// systemd came or went.
fn changed(context: *anyopaque) void {
    @import("native_settings.zig").changed(Host.from(context));
}
