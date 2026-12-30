//! Typing from outside, through virtual-keyboard-v1: wtype, wayvnc, remote
//! control. The input method's own virtual keyboard is in `native_text.zig`.
//!
//! Such a keyboard brings its own layout, often made up for the text at hand.
//! As in Classic, that is the layout in use while it types, for the shell and
//! every app, and its keys go where real ones would: to shortcuts, menus, the
//! input method or the window, but not to the lock screen.
//!
//! One layout is in use at a time, and what is down was pressed in it. So one
//! source waits for the keys of another, except the real keyboard: its next key
//! lets go of everything here and takes its own layout back
//! (`native_direct_input.zig`). What the seat forgets is forgotten here.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const text = @import("native_text.zig");
const input = @import("native_seat_input.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Keys = std.StaticBitSet(768); // KEY_CNT

const limit = 1024 * 1024;
const text_v1 = c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1;
const handlers = &c.seat_keyboard_events;

const Layout = struct {
    /// Our own copy, which nobody can write to.
    fd: c_int,
    size: u32,
    modifiers: u32,
    groups: u32,
};

const Modifiers = struct { depressed: u32 = 0, latched: u32 = 0, locked: u32 = 0, group: u32 = 0 };

const Keyboard = struct {
    link: c.struct_wl_list = .{},
    seat: *Seat,
    client: Client,
    layout: ?Layout = null,
    /// A keymap was sent, good or not.
    submitted: bool = false,
    modifiers: Modifiers = .{},
    held: Keys = .empty,

    fn of(resource: Resource) *Keyboard {
        return wl.owner(Keyboard, resource).?;
    }

    /// False if this may not type now. Else its layout is the one in use.
    fn use(self: *Keyboard) bool {
        const seat = self.seat;
        const server: *Server = seat.server;
        const layout = self.layout orelse return false;
        if (server.locker != null or server.capture_suspended or server.failed != 0) return false;
        // Made while the session was locked, on a seat without a keyboard.
        if (seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD == 0) if (server.devices_changed) |changed| changed(server.direct_input_owner);
        if (!seat.active or seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD == 0) return false;
        // The input method gets the keys that are typed here. It has a virtual
        // keyboard for those that it leaves to the app.
        if (text.ownsMethod(seat, self.client)) return false;
        if (server.keys_down) |down| if (down(server.direct_input_owner)) return false;
        if (keyboards.current == self) return true;
        if (keyboards.current) |other| if (other.held.count() != 0) return false;
        // The seat closes the descriptor that it replaces.
        const fd = c.fcntl(layout.fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return false;
        _ = leave(seat);
        keyboards.current = self;
        handlers.keymap.?(seat, null, text_v1, fd, layout.size);
        self.sendModifiers();
        return keyboards.current == self;
    }

    fn sendModifiers(self: *const Keyboard) void {
        const m = self.modifiers;
        handlers.modifiers.?(self.seat, null, 0, m.depressed, m.latched, m.locked, m.group);
    }

    /// Hands the real keyboard its layout back, if this one's is in use.
    fn finish(self: *Keyboard) void {
        if (keyboards.current == self) giveBack(self.seat);
        self.modifiers = .{};
        if (self.layout) |layout| _ = c.close(layout.fd);
        self.layout = null;
    }
};

// There is one seat in a process.
var keyboards: struct {
    all: c.struct_wl_list = .{},
    /// Whose layout is in use, if it is not the real one. Nobody else here has
    /// keys down.
    current: ?*Keyboard = null,
} = .{};

fn giveBack(seat: *Seat) void {
    const server: *Server = seat.server;
    if (server.own_layout) |own| own(server.direct_input_owner) else _ = leave(seat);
}

/// Lets go of the keys down here, while their layout is still in use. True if
/// it was: the caller has another one.
fn leave(raw: [*c]Seat) callconv(.c) bool {
    const seat: *Seat = raw;
    const self = keyboards.current orelse return false;
    const held = self.held;
    keyboards.current = null;
    self.held = .empty;
    // A lock on keys stays, and what was held is not held any more.
    self.modifiers.depressed = 0;
    self.modifiers.latched = 0;
    if (seat.active and seat.server.*.locker == null) {
        var codes = held.iterator(.{});
        while (codes.next()) |code| send(seat, @intCast(code), false);
    }
    return true;
}

/// The seat starts over: it knows no keys, and nobody hears of a release.
fn forget(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    var all = wl.Iterator(Keyboard, "link").init(&keyboards.all);
    while (all.next()) |keyboard| {
        keyboard.held = .empty;
        keyboard.modifiers = .{};
    }
    if (keyboards.current != null) giveBack(seat);
}

/// Not a real key: it does not open Start by a tap of Super, and does not count
/// as typing for a touchpad.
fn send(seat: *Seat, code: u32, pressed: bool) void {
    input.seat_physical_key(seat, c.frame_time_ms(), code, @intFromBool(pressed), false);
}

/// Other apps get this as their layout, so it has to be a real one, and the
/// client's own descriptor could change or shrink under them.
fn readLayout(fd: c_int, size: u32) ?Layout {
    if (size == 0 or size > limit) return null;
    var info: c.struct_stat = undefined;
    if (c.fstat(fd, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFREG or info.st_size < size) return null;
    const bytes = alloc.alloc(u8, size) catch return null;
    defer alloc.free(bytes);
    var length: usize = 0;
    while (length < size) {
        const count = std.c.pread(fd, bytes[length..].ptr, size - length, @intCast(length));
        if (count <= 0) return null;
        length += @intCast(count);
    }
    const description = std.mem.sliceTo(bytes, 0);
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return null;
    defer c.xkb_context_unref(context);
    c.xkb_context_set_log_level(context, c.XKB_LOG_LEVEL_CRITICAL);
    const map = c.xkb_keymap_new_from_buffer(context, description.ptr, description.len, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return null;
    defer c.xkb_keymap_unref(map);
    // Whole, also where the client's refers to files.
    const whole = c.xkb_keymap_get_as_string(map, c.XKB_KEYMAP_FORMAT_TEXT_V1);
    if (whole == null) return null;
    defer c.free(whole);
    const whole_size = c.strlen(whole) + 1;
    const count = c.xkb_keymap_num_mods(map);
    return .{
        .fd = @import("native_shared_keymap.zig").share(whole[0..whole_size]) orelse return null,
        .size = @intCast(whole_size),
        .modifiers = if (count >= 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(count)) - 1,
        .groups = c.xkb_keymap_num_layouts(map),
    };
}

fn keymap(_: Client, resource: Resource, format: u32, fd: c_int, size: u32) callconv(.c) void {
    defer _ = c.close(fd);
    const self = Keyboard.of(resource);
    self.finish();
    self.submitted = true;
    if (format == text_v1) self.layout = readLayout(fd, size);
}

fn ready(resource: Resource) ?*Keyboard {
    const self = Keyboard.of(resource);
    if (self.submitted) return self;
    c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_V1_ERROR_NO_KEYMAP, "keymap required");
    return null;
}

fn key(_: Client, resource: Resource, _: u32, code: u32, state: u32) callconv(.c) void {
    const self = ready(resource) orelse return;
    if (code == 0 or code >= Keys.bit_length) return;
    const held = self.held.isSet(code);
    switch (state) {
        c.WL_KEYBOARD_KEY_STATE_PRESSED => {
            if (held or !self.use()) return;
            self.held.set(code);
            send(self.seat, code, true);
        },
        // Its own only. One that was refused or taken away is not down.
        c.WL_KEYBOARD_KEY_STATE_RELEASED => {
            if (!held) return;
            self.held.unset(code);
            send(self.seat, code, false);
        },
        else => {},
    }
}

fn modifiers(_: Client, resource: Resource, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const self = ready(resource) orelse return;
    const layout = self.layout orelse return;
    if ((depressed | latched | locked) & ~layout.modifiers != 0 or group >= layout.groups) return;
    // Not kept for later: by then nobody may hold them any more.
    if (!self.use()) return;
    self.modifiers = .{ .depressed = depressed, .latched = latched, .locked = locked, .group = group };
    self.sendModifiers();
}

const requests: c.struct_zwp_virtual_keyboard_v1_interface = .{ .keymap = keymap, .key = key, .modifiers = modifiers, .destroy = wl.destroy_request };

/// The seat has a keyboard while there is one here, plugged in or not.
fn counted(server: *Server, delta: i32) void {
    server.virtual_keyboards += delta;
    if (server.devices_changed) |changed| changed(server.direct_input_owner);
}

fn gone(resource: Resource) callconv(.c) void {
    const self = Keyboard.of(resource);
    self.finish();
    c.wl_list_remove(&self.link);
    counted(self.seat.server, -1);
    alloc.destroy(self);
}

fn create(raw: [*c]Seat, client: Client, id: u32) callconv(.c) void {
    const seat: *Seat = raw;
    const self = alloc.create(Keyboard) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .seat = seat, .client = client };
    if (wl.create_resource(client, id, &c.zwp_virtual_keyboard_v1_interface, &requests, self, gone) == null) return alloc.destroy(self);
    c.wl_list_insert(&keyboards.all, &self.link);
    counted(seat.server, 1);
}

/// Where there is a real keyboard to share the seat with. Again after another
/// console had the devices.
pub fn install(server: *Server) void {
    if (server.create_outside_keyboard != null) return;
    c.wl_list_init(&keyboards.all);
    server.create_outside_keyboard = create;
    server.leave_outside_layout = leave;
    server.forget_outside_keys = forget;
}
