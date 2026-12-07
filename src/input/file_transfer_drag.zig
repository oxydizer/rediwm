//! Observes one compositor-validated drag. Callers keep the exact Wayland
//! receiver registration and lifetime listeners for the delivered resources.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const authority = @import("file_transfer_registry.zig");

pub const protected_mime = "application/x-rediwm-protected-file-transfer";

pub const Start = struct {
    device: *wl.DataDevice,
    source: *wl.DataSource,
    origin: *wl.Surface,
    serial: u32,

    pub fn matches(self: Start, event: *const wlr.Seat.event.RequestStartDrag) bool {
        if (event.drag.source == null or event.origin.resource != self.origin or event.serial != self.serial) return false;
        const client = event.drag.seat_client;
        if (client.client != self.source.getClient() or client.client != self.origin.getClient()) return false;
        return hasDevice(client, self.device);
    }
};

/// Maximum core resources examined for one protected lookup. Exhaustion
/// invalidates the lookup without changing ordinary wlroots routing.
const max_core_devices = 64;

pub fn hasDevice(client: *wlr.Seat.Client, expected: *wl.DataDevice) bool {
    var devices = client.data_devices.iterator(.forward);
    for (0..max_core_devices) |_| {
        const device = devices.next() orelse return false;
        if (device == expected) return true;
    }
    return false;
}

pub const Delivery = struct {
    device: *wl.DataDevice,
    surface: *wl.Surface,
    offer: *wl.DataOffer,
    serial: u32,
    action: ?authority.Action = null,
    accepted: bool = false,

    /// wlroots stores acceptance on the source, which siblings share.
    pub fn accept(self: *Delivery, offer: *wl.DataOffer, serial: u32, mime: ?[*:0]const u8) void {
        self.accepted = offer == self.offer and serial == self.serial and
            std.mem.eql(u8, std.mem.span(mime orelse return self.clearAcceptance()), protected_mime);
    }

    fn clearAcceptance(self: *Delivery) void {
        self.accepted = false;
    }

    pub fn setAction(self: *Delivery, offer: *wl.DataOffer, value: u32) void {
        if (self.offer == offer) self.action = actionFromWire(value);
    }

    pub fn binding(self: Delivery, drag: *const wlr.Drag, endpoint: authority.Endpoint) ?authority.Binding {
        if (!drag.dropped or !self.accepted) return null;
        const source = drag.source orelse return null;
        const focused = drag.focus orelse return null;
        const focus_client = drag.focus_client orelse return null;
        if (focused.resource != self.surface or self.offer.getClient() != focus_client.client) return null;
        const action = self.action orelse return null;
        if (!source.accepted or actionFromWire(@intCast(@backingInt(source.current_dnd_action))) != action) return null;

        var offers = drag.seat.drag_offers.iterator(.forward);
        for (0..max_core_devices) |_| {
            const offer = offers.next() orelse return null;
            if (offer.resource != self.offer) continue;
            const bit: u32 = @intCast(switch (action) {
                .copy => @backingInt(wl.DataDeviceManager.DndAction.Enum.copy),
                .move => @backingInt(wl.DataDeviceManager.DndAction.Enum.move),
            });
            if (offer.type != .drag or offer.source != source or offer.in_ask or
                source.actions < 0 or @as(u32, @intCast(source.actions)) & bit == 0 or offer.actions & bit == 0)
                return null;
            return .{ .receiver = self.receiver(endpoint), .action = action };
        }
        return null;
    }

    pub fn receiver(self: Delivery, endpoint: authority.Endpoint) authority.Receiver {
        return .{ .wayland = .{
            .endpoint = endpoint,
            .device = @fromBackingInt(@as(u64, @intFromPtr(self.device))),
            .surface = @fromBackingInt(@as(u64, @intFromPtr(self.surface))),
            .offer = @fromBackingInt(@as(u64, @intFromPtr(self.offer))),
        } };
    }
};

fn actionFromWire(value: u32) ?authority.Action {
    return switch (value) {
        @backingInt(wl.DataDeviceManager.DndAction.Enum.copy) => .copy,
        @backingInt(wl.DataDeviceManager.DndAction.Enum.move) => .move,
        else => null,
    };
}
