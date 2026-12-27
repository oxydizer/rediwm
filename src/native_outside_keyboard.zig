//! Typing from outside, through virtual-keyboard-v1: wtype, wayvnc, remote
//! control. The input method's own virtual keyboard is in `native_text.zig`.
//!
//! Such a keyboard brings its own layout, often made up for the text at hand.
//! As in Classic, that is the layout in use while it types, for the shell and
//! every app, and its keys go where real ones would: to shortcuts, menus, the
//! input method or the window, but not to the lock screen. The real keyboard
//! takes its own layout back with its next key (`native_direct_input.zig`).
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;

const limit = 1024 * 1024;
const text_v1 = c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1;
const handlers = &c.seat_keyboard_events;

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

    /// False if this may not type now. Else its layout is the one in use.
    fn use(self: *Keyboard) bool {
        const seat = self.seat;
        if (self.map < 0 or seat.server.*.locker != null or !seat.active) return false;
        if (current == self) return true;
        // The seat closes the descriptor that it replaces.
        const map = c.fcntl(self.map, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
        if (map < 0) return false;
        if (seat.leave_layout) |leaveOther| leaveOther(seat);
        current = self;
        seat.leave_layout = leave;
        handlers.keymap.?(seat, null, text_v1, map, self.size);
        self.sendModifiers();
        return true;
    }

    fn sendModifiers(self: *const Keyboard) void {
        const m = self.modifiers;
        handlers.modifiers.?(self.seat, null, 0, m[0], m[1], m[2], m[3]);
    }

    fn setMap(self: *Keyboard, map: c_int, size: u32) void {
        if (current == self) if (self.seat.server.*.own_layout) |own| own(self.seat.server.*.direct_input_owner) else leave(self.seat);
        if (self.map >= 0) _ = c.close(self.map);
        self.map = map;
        self.size = size;
        self.modifiers = @splat(0);
    }
};

/// Whose layout is in use, if it is not the real one. There is one seat.
var current: ?*Keyboard = null;

/// Nothing stays down. A lock has let go of the keys already.
fn leave(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    const self = current orelse return;
    current = null;
    seat.leave_layout = null;
    if (seat.server.*.locker == null) {
        var held = self.held.iterator(.{});
        while (held.next()) |code| handlers.key.?(seat, null, 0, c.frame_time_ms(), @intCast(code), 0);
    }
    self.held = .empty;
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
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    if (!self.use()) {
        // Such as a key that was down when the session locked.
        if (!pressed) self.held.unset(code);
        return;
    }
    if (self.held.isSet(code) == pressed) return;
    self.held.setValue(code, pressed);
    handlers.key.?(self.seat, null, 0, time, code, @intFromBool(pressed));
}

fn modifiers(_: Client, resource: Resource, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const self = ready(resource) orelse return;
    const known = current == self;
    self.modifiers = .{ depressed, latched, locked, group };
    if (self.use() and known) self.sendModifiers();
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
