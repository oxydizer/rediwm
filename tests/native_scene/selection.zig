const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const R = [*c]c.struct_wl_resource;

export fn start_drag(_: ?*c.struct_wl_client, _: R, _: R, _: R, _: R, _: u32) void {
    unreachable;
}
export fn drag_device_gone(_: *c.struct_clipboard, _: R) void {}
export fn drag_source_gone(_: *c.struct_data_source) void {}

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
