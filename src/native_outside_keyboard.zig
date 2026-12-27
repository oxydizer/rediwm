//! Typing from outside, through virtual-keyboard-v1: wtype, wayvnc, remote
//! control. The input method's own virtual keyboard is in `native_text.zig`.
//!
//! Such a keyboard brings its own layout, often made up for the text at hand.
//! So the app with the focus gets that layout before the keys, and the real
//! one back before anything else is typed there. The shell reads keys by the
//! real layout only: these never reach its menus or shortcuts, nor, as in
//! Classic, the lock screen.
const std = @import("std");
const c = @import("native_scene");
const focus = @import("native_seat_focus.zig");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;

const limit = 1024 * 1024;
const text_v1 = c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1;

const Keyboard = struct {
    seat: *Seat,
    map: c_int = -1,
    size: u32 = 0,
    modifiers: [4]u32 = @splat(0),
    held: std.StaticBitSet(768) = .empty,
    submitted: bool = false,

    fn of(resource: Resource) *Keyboard {
        return wl.owner(Keyboard, resource).?;
    }

    /// The app this types into, with this keyboard's layout in place.
    fn target(self: *Keyboard) ?*c.struct_surface {
        const seat = self.seat;
        if (self.map < 0 or seat.server.*.locker != null or !seat.active) return null;
        const surface: *c.struct_surface = seat.focus orelse return null;
        if (surface.base == null) return null;
        if (applied == self) return surface;
        focus.ownLayout(seat);
        self.held = .empty;
        applied = self;
        seat.outside_layout = restore;
        const serial = focus.nextSerial(seat);
        var keyboards = wl.Resources.init(&seat.keyboards);
        while (keyboards.next()) |resource| {
            if (!wl.owns(resource, surface)) continue;
            c.wl_keyboard_send_keymap(resource, text_v1, self.map, self.size);
            self.sendModifiers(resource, serial);
        }
        return surface;
    }

    fn sendModifiers(self: *const Keyboard, resource: Resource, serial: u32) void {
        const m = self.modifiers;
        c.wl_keyboard_send_modifiers(resource, serial, m[0], m[1], m[2], m[3]);
    }

    fn sendKey(self: *Keyboard, time: u32, code: u32, pressed: bool) void {
        const surface = self.target() orelse return;
        if (self.held.isSet(code) == pressed) return;
        self.held.setValue(code, pressed);
        const seat = self.seat;
        const serial = focus.nextSerial(seat);
        var keyboards = wl.Resources.init(&seat.keyboards);
        while (keyboards.next()) |resource| {
            if (!wl.owns(resource, surface)) continue;
            // Ctrl+C from a remote keyboard may set the clipboard, too.
            c.remember_input(seat, resource, serial);
            c.wl_keyboard_send_key(resource, serial, time, code, @intFromBool(pressed));
        }
    }

    fn setMap(self: *Keyboard, map: c_int, size: u32) void {
        if (applied == self) focus.ownLayout(self.seat);
        if (self.map >= 0) _ = c.close(self.map);
        self.map = map;
        self.size = size;
        self.modifiers = @splat(0);
    }
};

/// Whose layout the app with the focus has now. There is one seat.
var applied: ?*Keyboard = null;

/// The app gets the real layout back, with nothing left down.
fn restore(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    const self = applied orelse return;
    const surface = seat.focus;
    if (surface != null and surface.*.base != null) {
        var held = self.held.iterator(.{});
        while (held.next()) |code| self.sendKey(c.frame_time_ms(), @intCast(code), false);
    }
    self.held = .empty;
    applied = null;
    seat.outside_layout = null;
    if (surface == null or seat.keymap < 0) return;
    const serial = focus.nextSerial(seat);
    var keyboards = wl.Resources.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (!wl.owns(resource, surface)) continue;
        c.wl_keyboard_send_keymap(resource, seat.format, seat.keymap, seat.size);
        focus.sendModifiers(seat, resource, serial);
    }
}

/// Other apps get this text as their layout, so it has to be a real one. The
/// client's own descriptor could change or shrink under them.
fn readLayout(fd: c_int, size: u32) ?c_int {
    if (size == 0 or size > limit) return null;
    var info: c.struct_stat = undefined;
    if (c.fstat(fd, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFREG or info.st_size < size) return null;
    const bytes = alloc.alloc(u8, size + 1) catch return null;
    defer alloc.free(bytes);
    var length: usize = 0;
    while (length < size) {
        const count = std.c.pread(fd, bytes[length..].ptr, size - length, @intCast(length));
        if (count <= 0) return null;
        length += @intCast(count);
    }
    const text = std.mem.sliceTo(bytes[0..size], 0);
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return null;
    defer c.xkb_context_unref(context);
    const map = c.xkb_keymap_new_from_buffer(context, text.ptr, text.len, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return null;
    c.xkb_keymap_unref(map);
    bytes[text.len] = 0;
    return @import("native_shared_keymap.zig").share(bytes[0 .. text.len + 1]);
}

fn keymap(_: Client, resource: Resource, format: u32, fd: c_int, size: u32) callconv(.c) void {
    defer _ = c.close(fd);
    const self = Keyboard.of(resource);
    self.submitted = true;
    const map: c_int = if (format == text_v1) readLayout(fd, size) orelse -1 else -1;
    self.setMap(map, if (map < 0) 0 else @intCast(c.lseek(map, 0, c.SEEK_END)));
}

fn ready(resource: Resource) ?*Keyboard {
    const self = Keyboard.of(resource);
    if (self.submitted) return self;
    c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_V1_ERROR_NO_KEYMAP, "keymap required");
    return null;
}

fn key(_: Client, resource: Resource, time: u32, code: u32, state: u32) callconv(.c) void {
    const self = ready(resource) orelse return;
    if (code >= self.held.capacity()) return;
    c.idle_activity(self.seat);
    self.sendKey(time, code, state == c.WL_KEYBOARD_KEY_STATE_PRESSED);
}

fn modifiers(_: Client, resource: Resource, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const self = ready(resource) orelse return;
    const known = applied == self;
    self.modifiers = .{ depressed, latched, locked, group };
    const surface = self.target() orelse return;
    if (!known) return; // sent with the layout
    const serial = focus.nextSerial(self.seat);
    var keyboards = wl.Resources.init(&self.seat.keyboards);
    while (keyboards.next()) |target_keyboard| {
        if (wl.owns(target_keyboard, surface)) self.sendModifiers(target_keyboard, serial);
    }
}

const requests: c.struct_zwp_virtual_keyboard_v1_interface = .{ .keymap = keymap, .key = key, .modifiers = modifiers, .destroy = wl.destroy_request };

/// The seat has a keyboard while there is one here, plugged in or not.
fn counted(server: *c.struct_server, delta: i32) void {
    server.virtual_keyboards += delta;
    if (server.devices_changed) |changed| changed(server.direct_input_owner);
}

fn gone(resource: Resource) callconv(.c) void {
    const self = Keyboard.of(resource);
    self.setMap(-1, 0);
    counted(self.seat.server, -1);
    alloc.destroy(self);
}

fn create(raw: [*c]Seat, client: Client, id: u32) callconv(.c) void {
    const seat: *Seat = raw;
    const self = alloc.create(Keyboard) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .seat = seat };
    if (wl.create_resource(client, id, &c.zwp_virtual_keyboard_v1_interface, &requests, self, gone) == null) return alloc.destroy(self);
    counted(seat.server, 1);
}

pub export fn outside_keyboards_init(seat: *Seat) void {
    seat.outside_keyboard = create;
}
