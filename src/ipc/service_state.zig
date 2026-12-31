//! The `get_services` answer of both desktops, from the shared systemd client.
const std = @import("std");
const protocol = @import("protocol.zig");
const Client = @import("../systemd.zig").Client;

/// Never waits: the first answers may say `loading` and `analyzing`. Each one
/// keeps the client's list live for a while. Borrows its text.
pub fn answer(client: *Client, a: std.mem.Allocator) !protocol.Response {
    client.lease();
    const units = client.snapshot.units.items;
    // Without a list the status says why: nothing to time then.
    if (units.len > 0 and !client.busy() and !client.analyzed) client.analyze();
    const result = try a.alloc(protocol.ServiceData, units.len);
    for (units, result) |unit, *row| row.* = .{
        .name = unit.name,
        .description = unit.description,
        .active = unit.active,
        .sub = unit.sub,
        .startup = unit.startup,
        .trigger = unit.trigger,
        .activation_us = unit.time_us,
        .editable = unit.editable(),
    };
    return .{ .ok = .{ .services = .{
        .available = client.available(),
        .loading = client.awaitingList() or client.loading,
        .analyzing = client.analyzing,
        .timing_available = client.analyzed,
        .action_pending = client.action_pending,
        .boot_us = client.boot_us,
        .status = client.status(),
        .services = result,
    } } };
}
