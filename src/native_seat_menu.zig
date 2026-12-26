// Pointer serial and focus-scoped compositor-owned XDG menu. No timers.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const focus = @import("native_seat_focus.zig");
const model = @import("window_menu_model.zig");
const Origin = @import("native_repaint_origin.zig");
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_window_menu_box;
const left_button = 272;

pub fn clearLease(seat: *Seat) void {
    seat.menu_press_serial = 0;
    seat.menu_release_target = 0;
    seat.menu_release_serial = 0;
    seat.menu_release_press_serial = 0;
}

pub fn clear(seat: *Seat) bool {
    if (seat.server.*.window_menu.count == 0) return false;
    seat.server.*.window_menu = .{};
    c.desktop_window_menu_hide(seat.server);
    return true;
}

pub fn dismiss(seat: *Seat) void {
    if (clear(seat)) Origin.emit(seat.server, .seat_window_menu);
}

pub fn reset(seat: *Seat) void {
    _ = clear(seat);
    clearLease(seat);
    seat.menu_grab = false;
    seat.menu_keys = @splat(0);
}

fn rows(surface: *Surface) [3]u32 {
    const first: model.Action = if (surface.fullscreen) .exit_fullscreen else if (surface.maximized) .restore else .maximize;
    return .{ @backingInt(first), @backingInt(model.Action.minimize), @backingInt(model.Action.close) };
}

fn allowed(seat: *Seat, surface: *Surface) bool {
    const server: *Server = seat.server;
    const host = focus.hostOf(seat) orelse return false;
    return server.locker == null and host.window_menu_paint != null and !host.menu_open.?(host.context) and
        seat.active and seat.inside and seat.keymap >= 0 and !seat.inhibited and !seat.touch.emulating and
        seat.transfer == null and seat.grab.target == null and !seat.panel_grab and !seat.desktop_grab and !seat.dismiss_grab and
        c.popup_grab(server) == null and (server.layer_count == 0 or c.layer_keyboard(server) == null) and
        server.pending_focus == 0 and seat.selected == surface and seat.focus == surface and
        surface.root == surface and surface.map_id != 0 and surface.top != null and surface.base != null and
        surface.phase != c.INITIAL and !surface.xwayland and surface.owner == null and !surface.minimized and
        c.window_visible(surface) and c.window_modal(surface) == surface;
}

fn work(output: *const c.struct_output_head) Box {
    const box = if (output.usable.width > 0 and output.usable.height > 0) output.usable else output.box;
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn target(seat: *Seat) ?*Surface {
    const server: *Server = seat.server;
    const menu = &server.window_menu;
    if (menu.count != 3 or menu.target_id == 0 or menu.layout_revision != server.capture_layout_revision) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != menu.target_id) continue;
        if (!allowed(seat, surface) or !std.mem.eql(u32, &menu.actions, &rows(surface))) return null;
        for (server.heads[0..server.head_count]) |*output| {
            const b = work(output);
            const x: f64 = @floatFromInt(menu.box.x);
            const y: f64 = @floatFromInt(menu.box.y);
            const right = x + @as(f64, @floatFromInt(menu.box.width)) - 0.5;
            const bottom = y + @as(f64, @floatFromInt(menu.box.height)) - 0.5;
            if (model.contains(b, x, y) and model.contains(b, right, bottom)) return surface;
        }
        return null;
    }
    return null;
}

pub fn valid(raw: [*c]Server) callconv(.c) bool {
    const server: *Server = raw orelse return false;
    const seat: *Seat = server.seat orelse return false;
    return target(seat) != null;
}

pub fn open(raw: [*c]Surface, client: ?*c.struct_wl_client, binding: [*c]c.struct_wl_resource, serial: u32, x: i32, y: i32) callconv(.c) void {
    const surface: *Surface = raw orelse return;
    const server: *Server = surface.server;
    const seat: *Seat = server.seat orelse return;
    if (serial == 0 or client == null or binding == null or server.window_menu.count != 0 or seat.menu_grab or
        !allowed(seat, surface) or wl.owner(Seat, binding) != seat or c.wl_resource_get_client(binding) != client or
        c.wl_resource_get_client(surface.base) != client) return;
    const held = seat.buttons != 0 and seat.menu_press_serial == serial and seat.press_serial == serial and seat.hover != null and seat.hover.*.root == surface;
    const released = seat.buttons == 0 and seat.menu_release_target == surface.map_id and
        (seat.menu_release_serial == serial or seat.menu_release_press_serial == serial);
    if (!held and !released) return;
    if (surface.tree == null) return;
    const sx = @as(i64, surface.tree.*.node.x) + x;
    const sy = @as(i64, surface.tree.*.node.y) + y;
    const px: f64 = @floatFromInt(sx);
    const py: f64 = @floatFromInt(sy);
    if (!model.contains(surface.visual.box, px, py)) return;
    var bounds: ?Box = null;
    for (server.heads[0..server.head_count]) |*output| if (model.contains(output.box, px, py)) {
        bounds = work(output);
        break;
    };
    const b = bounds orelse return;
    const width = @min(model.natural_width, b.width);
    const h = model.height(3);
    if (width < 96 or h > b.height) return;
    const anchor: Box = .{ .x = @intCast(sx), .y = @intCast(sy), .width = 1, .height = 1 };
    if (!c.seat_take_serial(seat, client, serial, c.INPUT_ACTION)) return;
    clearLease(seat);
    seat.press_serial = 0;
    server.window_menu = .{ .target_id = surface.map_id, .layout_revision = server.capture_layout_revision, .box = model.place(Box, b, anchor, width, h), .actions = rows(surface), .count = 3, .selected = -1, .pressed = -1 };
    if (!c.desktop_window_menu_draw(server)) {
        _ = clear(seat);
        return;
    }
    seat.menu_grab = seat.buttons != 0;
    focus.sync(seat);
    Origin.emit(server, .seat_window_menu);
}

fn hit(seat: *Seat) i32 {
    const menu = &seat.server.*.window_menu;
    return if (model.hit(Box, menu.box, menu.count, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y))) |i| @intCast(i) else -1;
}

fn select(seat: *Seat, index: i32) void {
    const menu = &seat.server.*.window_menu;
    if (menu.selected == index) return;
    menu.selected = index;
    if (!c.desktop_window_menu_draw(seat.server)) _ = clear(seat);
    Origin.emit(seat.server, .seat_window_menu);
}

pub fn motion(seat: *Seat) void {
    if (target(seat) == null) return dismiss(seat);
    select(seat, hit(seat));
}

pub fn press(seat: *Seat, code: u32) void {
    if (target(seat) == null or code != left_button or hit(seat) < 0) return dismiss(seat);
    const index = hit(seat);
    seat.server.*.window_menu.pressed = index;
    select(seat, index);
}

fn activate(seat: *Seat, index: i32) void {
    const surface = target(seat) orelse return dismiss(seat);
    const menu = &seat.server.*.window_menu;
    if (index < 0 or index >= menu.count) return dismiss(seat);
    const action: model.Action = @fromBackingInt(@intCast(menu.actions[@intCast(index)]));
    _ = clear(seat);
    switch (action) {
        .maximize, .restore => _ = c.window_toggle_mode(surface, false),
        .exit_fullscreen => _ = c.window_toggle_mode(surface, true),
        .minimize => c.window_minimize(surface),
        .close => c.window_close(surface),
    }
    Origin.emit(seat.server, .seat_window_menu);
}

pub fn release(seat: *Seat, code: u32) void {
    const menu = &seat.server.*.window_menu;
    if (menu.count == 0 or menu.pressed < 0) return;
    const index = menu.pressed;
    menu.pressed = -1;
    if (code == left_button and hit(seat) == index) activate(seat, index);
}

pub fn takeKey(seat: *Seat, code: u32) bool {
    if (code >= 768) return false;
    const mask = @as(u64, 1) << @intCast(code % 64);
    const word = &seat.menu_keys[code / 64];
    const taken = word.* & mask != 0;
    word.* &= ~mask;
    return taken;
}

pub fn key(seat: *Seat, code: u32) void {
    if (code < 768) seat.menu_keys[code / 64] |= @as(u64, 1) << @intCast(code % 64);
    if (target(seat) == null) return dismiss(seat);
    const host = focus.hostOf(seat).?;
    if (host.shortcut.?(host.context, code) == c.SHORTCUT_LOCK) {
        _ = clear(seat);
        c.lock_local(seat.server);
        return;
    }
    const menu = &seat.server.*.window_menu;
    switch (code) {
        1 => dismiss(seat),
        103 => select(seat, if (menu.selected <= 0) 2 else menu.selected - 1),
        15, 108 => select(seat, if (menu.selected >= 2) 0 else menu.selected + 1),
        28, 96, 57 => if (menu.selected >= 0) activate(seat, menu.selected),
        else => {},
    }
}
