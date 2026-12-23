const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const R = [*c]c.struct_wl_resource;

test "selection offers lose authority permanently and serial reuse is scoped to primary ownership" {
    inline for (.{ false, true }) |primary| {
        var seat: c.struct_seat = .{};
        const client: *c.struct_wl_client = @ptrCast(&seat);
        var surface: c.struct_surface = .{ .base = h.entries[7].handle() };
        surface.base.*.client = client;
        seat.focus = &surface;
        h.globals = 0;
        h.errors = 0;
        try expect(c.clipboard_init(&seat, null));
        const clip = if (primary) &seat.primary else &seat.clipboard;
        c.clipboard_focus(&seat, client);
        h.bindings[@intFromBool(primary)].?(client, clip, if (primary) 1 else 3, 1);
        const m = h.entries[1].handle();
        const manager = h.entries[1].requests(if (primary) c.struct_zwp_primary_selection_device_manager_v1_interface else c.struct_wl_data_device_manager_interface);
        const create = if (primary) manager.create_source.? else manager.create_data_source.?;
        const device = if (primary) manager.get_device.? else manager.get_data_device.?;
        device(client, m, 2, null);
        const d = h.entries[2].handle();
        const set = h.entries[2].requests(if (primary) c.struct_zwp_primary_selection_device_v1_interface else c.struct_wl_data_device_interface).set_selection.?;
        c.remember_input(&seat, d, 42);
        create(client, m, 3);
        const s = h.entries[3].handle();
        const offer = h.entries[3].requests(if (primary) c.struct_zwp_primary_selection_source_v1_interface else c.struct_wl_data_source_interface).offer.?;
        offer(client, s, "text/plain");
        offer(client, s, "text/plain");
        set(client, d, s, 42);
        try expect(clip.source != null and clip.source.*.resource == s);
        try expect(clip.source.*.types.size == @sizeOf(usize));
        offer(client, s, "text/html");
        try expect(!c.source_advertised(clip.source, "text/html"));
        set(client, d, s, 42);
        try expect(h.errors == 0 and h.entries[0].data != null);
        c.clipboard_focus(&seat, null);
        try expect(h.entries[0].data == null and clip.owner_serial == if (primary) @as(u32, 0) else 42);
        c.wl_resource_destroy(h.entries[0].handle());
        c.clipboard_focus(&seat, client);
        create(client, m, 4);
        set(client, d, h.entries[4].handle(), 42);
        try expect(clip.source.*.resource == s);
        c.wl_resource_destroy(s);
        try expect(clip.source == null and h.entries[0].data == null);
        for ([_]usize{ 0, 4, 2, 1 }) |index| c.wl_resource_destroy(h.entries[index].handle());
        h.entries[7] = .{};
    }
}

extern fn pipe(*[2]c_int) c_int;
extern fn close(c_int) c_int;
var received: c_int = -1;
fn forward(_: [*c]c.struct_data_source, fd: c_int) callconv(.c) void {
    received = fd;
}

test "foreign transfer takes only advertised descriptors and rejected transfers close" {
    var mime = [_]u8{ 'a', 0 };
    var ptr: [*c]u8 = &mime;
    var source: c.struct_data_source = .{ .receive = forward, .types = .{ .data = @ptrCast(&ptr), .size = @sizeOf(@TypeOf(ptr)) } };
    var fds: [2]c_int = undefined;
    try expect(pipe(&fds) == 0);
    c.source_send(&source, "other", fds[0]);
    try expect(close(fds[0]) == -1 and received == -1);
    c.source_send(&source, "a", fds[1]);
    try expect(received == fds[1] and close(fds[1]) == 0);
}

export fn seat_begin_drag(_: *c.struct_seat) void {}
test "drop outlives grab only for an accepted offer and matching enter serial" {
    const touch = @import("touch.zig");
    defer touch.hit = null;
    for (0..4) |scenario| {
        var server: c.struct_server = .{};
        var seat: c.struct_seat = .{ .server = &server, .buttons = 1, .press_serial = 55 };
        const client: *c.struct_wl_client = @ptrCast(&seat);
        var surface: c.struct_surface = .{ .base = h.entries[7].handle() };
        surface.root = &surface;
        surface.base.*.client = client;
        seat.focus = &surface;
        seat.hover = &surface;
        touch.hit = &surface;
        h.globals = 0;
        h.errors = 0;
        c.wl_list_init(&h.notifications);
        try expect(c.clipboard_init(&seat, null));
        h.bindings[0].?(client, &seat.clipboard, 3, 1);
        const m = h.entries[1].handle();
        const manager = h.entries[1].requests(c.struct_wl_data_device_manager_interface);
        manager.get_data_device.?(client, m, 2, null);
        manager.create_data_source.?(client, m, 3);
        const d = h.entries[2].handle();
        const s = h.entries[3].handle();
        h.entries[3].requests(c.struct_wl_data_source_interface).offer.?(client, s, "text/plain");
        c.remember_input(&seat, d, 55);
        if (scenario == 3) server.locker = @ptrCast(@alignCast(&server));
        c.start_drag(client, d, s, surface.base, null, 55);
        if (scenario == 3) {
            try expect(seat.transfer == null);
        } else {
            try expect(seat.transfer != null and h.entries[0].data != null);
            const offer = h.entries[0].handle();
            const ops = h.entries[0].requests(c.struct_wl_data_offer_interface);
            ops.set_actions.?(client, offer, 3, 3);
            try expect(h.errors == 1 and h.last_error == c.WL_DATA_OFFER_ERROR_INVALID_ACTION);
            ops.set_actions.?(client, offer, 1, 1);
            ops.accept.?(client, offer, if (scenario == 1) touch.serial +% 1 else touch.serial, "text/plain");
            if (scenario == 2) {
                surface.root = null;
                c.drag_sync(&seat);
            } else c.drag_release(&seat);
            try expect(seat.transfer == null and c.wl_list_empty(&h.notifications) != 0);
            if (scenario == 0) {
                try expect(h.entries[0].data != null);
                ops.finish.?(client, offer);
            }
            try expect(h.entries[0].data == null);
            c.wl_resource_destroy(offer);
        }
        for ([_]usize{ 3, 2, 1 }) |index| c.wl_resource_destroy(h.entries[index].handle());
        h.entries[7] = .{};
    }
}
