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

test "ordinary image selection reassertion is inert after replacement, rejection, and clear" {
    var seat: c.struct_seat = .{};
    const client: *c.struct_wl_client = @ptrCast(&seat);
    var surface: c.struct_surface = .{ .base = h.entries[7].handle() };
    surface.base.*.client = client;
    seat.focus = &surface;
    h.globals = 0;
    h.errors = 0;
    h.events = @splat(0);
    try expect(c.clipboard_init(&seat, null));
    const clip = &seat.clipboard;
    c.clipboard_focus(&seat, client);
    h.bindings[0].?(client, clip, 3, 1);
    const m = h.entries[1].handle();
    const manager = h.entries[1].requests(c.struct_wl_data_device_manager_interface);
    manager.get_data_device.?(client, m, 2, null);
    const d = h.entries[2].handle();
    const set = h.entries[2].requests(c.struct_wl_data_device_interface).set_selection.?;
    const ids = [_]u32{ 3, 4, 5, 6, 8, 9 };
    defer {
        for (ids) |id| c.wl_resource_destroy(h.entries[id].handle());
        for ([_]usize{ 0, 2, 1 }) |id| c.wl_resource_destroy(h.entries[id].handle());
        h.entries[7] = .{};
    }
    for (ids) |id| {
        manager.create_data_source.?(client, m, id);
        const r = h.entries[id].handle();
        const offer = h.entries[id].requests(c.struct_wl_data_source_interface).offer.?;
        for ([_][*:0]const u8{ "image/png", "text/html", "text/uri-list" }) |mime| offer(client, r, mime);
    }
    const first = h.entries[3].handle();
    const replacement = h.entries[4].handle();
    const fresh = h.entries[5].handle();
    const rejected = h.entries[6].handle();
    const fresh_after_reject = h.entries[8].handle();
    const fresh_after_clear = h.entries[9].handle();
    c.remember_input(&seat, d, 42);
    set(client, d, first, 42);
    try expect(clip.source != null and clip.source.*.resource == first);
    try expect(c.source_advertised(clip.source, "image/png") and c.source_advertised(clip.source, "text/html") and c.source_advertised(clip.source, "text/uri-list"));
    set(client, d, first, 42);
    try expect(h.errors == 0 and clip.source.*.resource == first);
    c.remember_input(&seat, d, 43);
    set(client, d, replacement, 43);
    try expect(clip.source.*.resource == replacement);
    const cancellation_count = h.events[c.WL_DATA_SOURCE_CANCELLED];
    try expect(cancellation_count == 1);
    c.remember_input(&seat, d, 44);
    const revision_after_replace = clip.revision;
    set(client, d, first, 44);
    try expect(h.errors == 0 and h.events[c.WL_DATA_SOURCE_CANCELLED] == cancellation_count);
    try expect(clip.source.*.resource == replacement and clip.revision == revision_after_replace and clip.owner_serial == 43);
    // The replay did not consume the valid new serial.
    set(client, d, fresh, 44);
    try expect(clip.source.*.resource == fresh and clip.owner_serial == 44);
    set(client, d, rejected, 0);
    try expect(h.errors == 0 and clip.source.*.resource == fresh);
    c.remember_input(&seat, d, 45);
    const revision_after_reject = clip.revision;
    set(client, d, rejected, 45);
    try expect(h.errors == 0 and clip.source.*.resource == fresh and clip.revision == revision_after_reject);
    set(client, d, fresh_after_reject, 45);
    try expect(clip.source.*.resource == fresh_after_reject);
    c.remember_input(&seat, d, 46);
    set(client, d, null, 46);
    try expect(clip.source == null);
    c.remember_input(&seat, d, 47);
    const revision_after_clear = clip.revision;
    set(client, d, first, 47);
    try expect(h.errors == 0 and clip.source == null and clip.revision == revision_after_clear);
    set(client, d, fresh_after_clear, 47);
    try expect(clip.source != null and clip.source.*.resource == fresh_after_clear);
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

var sent_local: [256]u8 = undefined;
var sent_len: usize = 0;
var local_sends: usize = 0;
fn sendLocal(_: ?*anyopaque, bytes: [*c]const u8, len: usize, fd: c_int) callconv(.c) void {
    // The host must copy the payload before returning and take the FD.
    @memcpy(sent_local[0..len], bytes[0..len]);
    sent_len = len;
    local_sends += 1;
    _ = close(fd);
}

test "desktop file selection publishes both copied-files formats and retires on replacement" {
    const host: c.struct_desktop_host = .{ .clipboard_limit = 1024, .clipboard_send = sendLocal };
    var server: c.struct_server = .{ .desktop_input = &host, .desktop_selected = true };
    var seat: c.struct_seat = .{ .server = &server };
    server.seat = &seat;
    h.globals = 0;
    try expect(c.clipboard_init(&seat, null));
    defer c.desktop_clipboard_clear_owned(&server);
    var uris = "file:///tmp/a%20b\r\n".*;
    try expect(c.desktop_clipboard_files(&server, &uris, uris.len, true));
    uris[8] = 'x'; // The source owns its contents.
    try expect(c.desktop_clipboard_paste_files(&server) == -2);

    var pipes: [2]c_int = undefined;
    try expect(pipe(&pipes) == 0);
    defer _ = close(pipes[0]);
    sent_len = 0;
    local_sends = 0;
    c.source_send(seat.clipboard.source, "x-special/gnome-copied-files", pipes[1]);
    try std.testing.expectEqualStrings("cut\nfile:///tmp/a%20b\r\n", sent_local[0..sent_len]);
    try expect(local_sends == 1 and close(pipes[1]) == -1);
    var uri_pipe: [2]c_int = undefined;
    try expect(pipe(&uri_pipe) == 0);
    defer _ = close(uri_pipe[0]);
    c.source_send(seat.clipboard.source, "text/uri-list", uri_pipe[1]);
    try std.testing.expectEqualStrings("file:///tmp/a%20b\r\n", sent_local[0..sent_len]);

    // Lock and unfocused desktop reject new selection publication/paste.
    server.desktop_selected = false;
    try expect(!c.desktop_clipboard_files(&server, &uris, uris.len, false));
    try expect(c.desktop_clipboard_paste_files(&server) == -1);
    server.desktop_selected = true;
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.desktop_clipboard_files(&server, &uris, uris.len, false));
    try expect(c.desktop_clipboard_paste_files(&server) == -1);
    var locked_pipe: [2]c_int = undefined;
    try expect(pipe(&locked_pipe) == 0);
    defer _ = close(locked_pipe[0]);
    c.source_send(seat.clipboard.source, "text/uri-list", locked_pipe[1]);
    try expect(local_sends == 2 and close(locked_pipe[1]) == -1);
    server.locker = null;

    // Replacing with an external source must no longer route to the desktop's
    // cached paths, and requesting that source owns a new read descriptor.
    var mime = "text/uri-list".*;
    var ptr: [*c]u8 = &mime;
    var foreign: c.struct_data_source = .{ .clipboard = &seat.clipboard, .receive = forward, .types = .{ .data = @ptrCast(&ptr), .size = @sizeOf(@TypeOf(ptr)) } };
    c.clipboard_replace(&seat.clipboard, &foreign);
    received = -1;
    const fd = c.desktop_clipboard_paste_files(&server);
    try expect(fd >= 0 and received >= 0 and received != fd);
    _ = close(fd);
    _ = close(received);
    c.desktop_clipboard_clear_owned(&server);
    try expect(seat.clipboard.source == &foreign);
    c.clipboard_replace(&seat.clipboard, null);
}

fn testMenuOpen(context: ?*anyopaque) callconv(.c) bool {
    const active: *bool = @ptrCast(@alignCast(context orelse return false));
    return active.*;
}

test "internal desktop text selection is copied, uses preferred text MIME, and fences lock and focus" {
    var menu_open = false;
    const host: c.struct_desktop_host = .{ .clipboard_limit = 1024, .clipboard_send = sendLocal, .menu_open = testMenuOpen, .context = &menu_open };
    var server: c.struct_server = .{ .desktop_input = &host, .desktop_selected = true };
    var seat: c.struct_seat = .{ .server = &server, .desktop_focus = true, .active = true };
    server.seat = &seat;
    h.globals = 0;
    try expect(c.clipboard_init(&seat, null));
    defer c.desktop_clipboard_clear_owned(&server);
    var text = "note text".*;
    try expect(c.desktop_clipboard_text(&server, &text, text.len));
    text[0] = 'X';
    for ([_][*:0]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT" }) |mime| {
        try expect(c.source_advertised(seat.clipboard.source, mime));
    }
    sent_len = 0;
    local_sends = 0;
    const fd = c.desktop_clipboard_paste_text(&server);
    try expect(fd >= 0);
    _ = close(fd);
    try std.testing.expectEqualStrings("note text", sent_local[0..sent_len]);
    try expect(local_sends == 1);
    try expect(c.desktop_clipboard_paste_files(&server) == -1);
    const before = seat.clipboard.source;
    var invalid = [_]u8{0xff};
    try expect(!c.desktop_clipboard_text(&server, &invalid, invalid.len));
    seat.desktop_focus = false;
    try expect(!c.desktop_clipboard_text_access(&server));
    try expect(c.desktop_clipboard_paste_text(&server) == -1);
    try expect(!c.desktop_clipboard_text(&server, &text, text.len));
    seat.desktop_focus = true;
    seat.active = false;
    try expect(c.desktop_clipboard_paste_text(&server) == -1);
    seat.active = true;
    server.locker = @ptrCast(@alignCast(&server));
    try expect(c.desktop_clipboard_paste_text(&server) == -1);
    try expect(!c.desktop_clipboard_text(&server, &text, text.len));
    try expect(seat.clipboard.source == before);
    var pipes: [2]c_int = undefined;
    try expect(pipe(&pipes) == 0);
    c.source_send(seat.clipboard.source, "text/plain", pipes[1]);
    try expect(local_sends == 1 and close(pipes[1]) == -1);
    _ = close(pipes[0]);
    server.locker = null;

    // Start can own keyboard focus even with a client selected. Access still
    // requires the active seat, internal focus and an unlocked session.
    server.desktop_selected = false;
    try expect(!c.desktop_clipboard_text_access(&server));
    menu_open = true;
    try expect(c.desktop_clipboard_text_access(&server));
    seat.desktop_focus = false;
    try expect(!c.desktop_clipboard_text_access(&server));
    seat.desktop_focus = true;
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.desktop_clipboard_text_access(&server));
    server.locker = null;
    menu_open = false;
    try expect(!c.desktop_clipboard_text_access(&server));
    server.desktop_selected = true;

    // Replacing a text selection with files changes MIME and preserves cut.
    const file = "file:///tmp/a\r\n";
    try expect(c.desktop_clipboard_files(&server, file, file.len, false));
    try expect(!c.source_advertised(seat.clipboard.source, "text/plain"));
    try expect(c.desktop_clipboard_paste_text(&server) == -1);
    try expect(c.desktop_clipboard_paste_files(&server) == -2);
}

fn controlFixturePublish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

test "data-control source is single-use and stale offer descriptors close at lock and release" {
    var server: c.struct_server = .{ .publish = controlFixturePublish };
    var seat: c.struct_seat = .{ .server = &server, .active = true };
    server.seat = &seat;
    const client: *c.struct_wl_client = @ptrCast(&seat);
    h.globals = 0;
    h.errors = 0;
    try expect(c.clipboard_init(&seat, null));
    try expect(h.globals == 3);
    h.bindings[2].?(client, &seat, 1, 1);
    const m = h.entries[1].handle();
    const manager = h.entries[1].requests(c.struct_ext_data_control_manager_v1_interface);
    h.entries[7].data = &seat;
    manager.get_data_device.?(client, m, 2, h.entries[7].handle());
    const d = h.entries[2].handle();
    const device = h.entries[2].requests(c.struct_ext_data_control_device_v1_interface);
    manager.create_data_source.?(client, m, 3);
    const src = h.entries[3].handle();
    const source = h.entries[3].requests(c.struct_ext_data_control_source_v1_interface);
    source.offer.?(client, src, "image/png");
    device.set_selection.?(client, d, src);
    try expect(seat.clipboard.source != null and seat.clipboard.source.*.resource == src and seat.primary.source == null);
    try expect(c.source_advertised(seat.clipboard.source, "image/png"));
    source.offer.?(client, src, "text/plain");
    try expect(h.last_error == c.EXT_DATA_CONTROL_SOURCE_V1_ERROR_INVALID_OFFER);
    device.set_primary_selection.?(client, d, src);
    try expect(h.last_error == c.EXT_DATA_CONTROL_DEVICE_V1_ERROR_USED_SOURCE and seat.primary.source == null);
    const stale = h.entries[0].handle();
    server.locker = &server.guard;
    server.clipboard_access_changed.?(&seat);
    try expect(seat.clipboard.source.*.resource == src and !seat.clipboard.control_available);
    const offer = h.entries[0].requests(c.struct_ext_data_control_offer_v1_interface);
    var fds: [2]c_int = undefined;
    try expect(pipe(&fds) == 0);
    offer.receive.?(client, stale, "image/png", fds[1]);
    try expect(close(fds[1]) == -1);
    _ = close(fds[0]);
    c.wl_resource_destroy(stale);
    manager.create_data_source.?(client, m, 4);
    device.set_selection.?(client, d, h.entries[4].handle());
    try expect(seat.clipboard.source.*.resource == src);
    server.locker = null;
    server.clipboard_access_changed.?(&seat);
    try expect(seat.clipboard.control_available and seat.clipboard.source.*.resource == src);
    device.set_selection.?(client, d, null);
    try expect(seat.clipboard.source == null);
    c.wl_resource_destroy(h.entries[0].handle());
    for ([_]usize{ 4, 3, 2, 1 }) |index| c.wl_resource_destroy(h.entries[index].handle());
    h.entries[7] = .{};
}
