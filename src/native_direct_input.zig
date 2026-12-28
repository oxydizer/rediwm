// Physical input for the seat-managed output. libseat owns authorization,
// libinput owns device discovery, and the common seat routes all events.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const motions = @import("native_direct_motion.zig");
const strict_dwt = @import("input/strict_dwt.zig");
const pointer_devices = @import("native_direct_pointer.zig");
const touch_devices = @import("native_direct_touch.zig");
const state_note = @import("native_state_note.zig");
const note = state_note.changed;
const TestLease = @import("native_test_key_lease.zig").Lease;
const ButtonLease = @import("native_test_button_lease.zig").Lease;
const HeldKeys = @import("native_held_keys.zig").For(?*c.struct_libinput_device);
const keyboard_group = @import("native_keyboard_group.zig");
const switcher = @import("native_switcher.zig");
const navigation = @import("native_navigation.zig");
const Navigation = union(enum) { swipe: navigation.Swipe, pinch: navigation.Pinch };
const NavigationEnd = enum { cancel, finish, invalid, retire };
const alloc = std.heap.c_allocator;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Cursor = c.struct_direct_cursor;
const EventType = c.enum_libinput_event_type;
const Devices = wl.Iterator(Device, "link");

const Physical = struct {
    seat: *c.struct_libinput_seat,
    keyboard: ?strict_dwt.Keyboard,
    pad: ?strict_dwt.Pointer,
};

const Device = struct {
    link: c.struct_wl_list = .{},
    fd: c_int = -1,
    id: c_int = -1,
};

fn lastError() c_int {
    return std.c._errno().*;
}

// KEY_CNT of the kernel.
const key_count = 0x300;

pub const Input = struct {
    seat: *Seat,
    session: ?*c.struct_libseat,
    context: ?*c.struct_libinput = null,
    events: ?*c.struct_wl_event_source = null,
    devices: c.struct_wl_list = .{},
    settings: c.struct_input_settings = .{},
    pointer_settings: c.struct_direct_pointers = .{},
    motion: c.struct_direct_motion = .{},
    touch_settings: c.struct_direct_touches = .{},
    state: ?*c.struct_xkb_state = null,
    arrow: ?*c.pixman_image_t = null,
    // Distinct from a client image's revisions, so a new arrow is uploaded.
    arrow_revision: u64 = 0,
    keyboards: i32 = 0,
    pointers: i32 = 0,
    touches: i32 = 0,
    navigation: ?Navigation = null,
    test_gesture: ?@import("native_test_gesture.zig").Lease = null,
    navigation_device: ?*c.struct_libinput_device = null,
    // Every keyboard, and the keys down on it whoever consumed them.
    held: HeldKeys = .{},
    // Keys that asked for a console, until each is up again.
    console_keys: std.StaticBitSet(key_count) = .empty,
    test_keys: TestLease = .{},
    test_button: ?ButtonLease = null,
    test_button_dispatching: bool = false,
    test_button_reset_pending: bool = false,
    test_dispatching: bool = false,
    test_reset_pending: bool = false,
    // Only verified, live physical keyboards and touchpads appear here.
    physical: std.AutoHashMapUnmanaged(*c.struct_libinput_device, Physical) = .empty,
    collecting_probe: bool = false,
    probe_ns: u64 = 0,
    probe_count: u64 = 0,

    fn release(self: *Input, device: *Device) void {
        c.wl_list_remove(&device.link);
        _ = c.libseat_close_device(self.session, device.id);
        _ = c.close(device.fd);
        alloc.destroy(device);
    }

    // The compositor has already changed into its private runtime. Only a
    // read-only descriptor is shared with clients, even for old seat versions.
    fn sharedKeymap(text: []const u8) ?c_int {
        var path = ".native-keymap-XXXXXX".*;
        const writer = c.mkstemp(&path);
        if (writer < 0) return null;
        defer _ = c.close(writer);
        const reader = c.open(&path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
        const unlinked = c.unlink(&path) == 0;
        if (unlinked and reader >= 0 and text.len <= std.math.maxInt(u32) and
            c.write(writer, text.ptr, text.len) == @as(isize, @intCast(text.len))) return reader;
        if (reader >= 0) _ = c.close(reader);
        return null;
    }

    fn startKeyboard(self: *Input) bool {
        const map: ?*c.struct_xkb_keymap = @ptrCast(self.settings.keymap);
        self.state = c.xkb_state_new(map) orelse return false;
        // Preserve the last confirmed locked layout over VT pauses, output
        // sleep, or removal and replacement of the physical keyboard.
        _ = keyboard_group.change(c, self.state, self.seat.server.*.direct_keyboard_group);
        const text = c.xkb_keymap_get_as_string(map, c.XKB_KEYMAP_FORMAT_TEXT_V1);
        if (text == null) return false;
        defer c.free(text);
        const size = c.strlen(text) + 1;
        const reader = sharedKeymap(text[0..size]) orelse return false;
        const handlers = &c.seat_keyboard_events;
        handlers.keymap.?(self.seat, null, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, reader, @intCast(size));
        handlers.repeat_info.?(self.seat, null, self.settings.rate, self.settings.delay);
        var keys: c.struct_wl_array = .{};
        handlers.enter.?(self.seat, null, 0, null, &keys);
        self.emitModifiers();
        return true;
    }

    fn makeArrow(settings: *const c.struct_input_settings) ?*c.pixman_image_t {
        return c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, settings.width, settings.height, @constCast(settings.arrow), settings.width * 4);
    }

    // Take the host's current keymap, repeat and arrow while no key is down.
    // The devices, their settings and the pointer position stay as they are.
    fn reloadKeyboard(self: *Input) bool {
        const server: *Server = self.seat.server;
        const host = server.desktop_input;
        var next: c.struct_input_settings = .{};
        if (!host.*.input_settings.?(host.*.context, &next)) return false;
        const arrow = makeArrow(&next) orelse {
            c.xkb_keymap_unref(@ptrCast(next.keymap));
            return false;
        };
        if (self.arrow) |old| _ = c.pixman_image_unref(old);
        self.arrow = arrow;
        self.arrow_revision += 1;
        const previous = self.settings;
        self.settings = next;
        if (sameKeymap(@ptrCast(previous.keymap), @ptrCast(next.keymap)) or self.state == null) {
            if (self.state != null and (previous.rate != next.rate or previous.delay != next.delay))
                c.seat_keyboard_events.repeat_info.?(self.seat, null, next.rate, next.delay);
        } else {
            const old_state = self.state;
            if (!self.startKeyboard()) {
                // Keep typing with the keymap every client already has.
                if (self.state != old_state) if (self.state) |state| c.xkb_state_unref(state);
                self.state = old_state;
                c.xkb_keymap_unref(@ptrCast(next.keymap));
                self.settings.keymap = previous.keymap;
                return true;
            }
            c.xkb_state_unref(old_state);
        }
        c.xkb_keymap_unref(@ptrCast(previous.keymap));
        if (server.batch_frames) @import("native_repaint_origin.zig").emit(server, .direct_input_capabilities);
        return true;
    }

    fn sameKeymap(first: ?*c.struct_xkb_keymap, second: ?*c.struct_xkb_keymap) bool {
        const one = c.xkb_keymap_get_as_string(first, c.XKB_KEYMAP_FORMAT_TEXT_V1);
        defer c.free(one);
        const two = c.xkb_keymap_get_as_string(second, c.XKB_KEYMAP_FORMAT_TEXT_V1);
        defer c.free(two);
        return one != null and two != null and c.strcmp(one, two) == 0;
    }

    fn capabilities(self: *Input) bool {
        const seat = self.seat;
        const server: *Server = seat.server;
        const old = seat.capabilities;
        var flags: u32 = 0;
        if (self.keyboards != 0) flags |= c.WL_SEAT_CAPABILITY_KEYBOARD;
        if (self.pointers != 0 or self.touches != 0) flags |= c.WL_SEAT_CAPABILITY_POINTER;
        if (self.touches != 0) flags |= c.WL_SEAT_CAPABILITY_TOUCH;
        if (flags == old) return true;
        const lost = old & ~flags;
        const gained = flags & ~old;
        if (lost & c.WL_SEAT_CAPABILITY_TOUCH != 0) c.seat_touch_events.cancel.?(&seat.touch, null);
        if (lost & c.WL_SEAT_CAPABILITY_POINTER != 0) c.seat_pointer_events.leave.?(seat, null, 0, null);
        if (lost & c.WL_SEAT_CAPABILITY_KEYBOARD != 0) {
            c.seat_keyboard_events.leave.?(seat, null, 0, null);
            c.xkb_state_unref(self.state);
            self.state = null;
            _ = c.close(seat.keymap);
            seat.keymap = -1;
        }
        if (gained & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and !self.startKeyboard()) return false;
        if (gained & c.WL_SEAT_CAPABILITY_POINTER != 0) {
            const layout = server.logical;
            var x: f64 = @floatFromInt(layout.x + @divTrunc(layout.width, 2));
            var y: f64 = @floatFromInt(layout.y + @divTrunc(layout.height, 2));
            c.output_clamp(server, &x, &y);
            c.seat_pointer_events.enter.?(seat, null, 0, null, c.wl_fixed_from_double(x), c.wl_fixed_from_double(y));
        }
        c.seat_capabilities(seat, flags);
        if (server.batch_frames) @import("native_repaint_origin.zig").emit(server, .direct_input_capabilities);
        return true;
    }

    fn cancelTouch(self: *Input) void {
        c.seat_touch_events.cancel.?(&self.seat.touch, null);
    }

    fn addPhysical(self: *Input, device: *c.struct_libinput_device) bool {
        const seat = c.libinput_device_get_seat(device) orelse return true;
        const keyboard = c.libinput_device_has_capability(device, c.LIBINPUT_DEVICE_CAP_KEYBOARD) != 0 and
            strict_dwt.physical(c, device, "ID_INPUT_KEYBOARD");
        const pad = c.libinput_device_has_capability(device, c.LIBINPUT_DEVICE_CAP_POINTER) != 0 and
            strict_dwt.physical(c, device, "ID_INPUT_TOUCHPAD") and
            !strict_dwt.physical(c, device, "ID_INPUT_POINTINGSTICK");
        if (!keyboard and !pad) return true;
        self.physical.put(alloc, device, .{
            .seat = seat,
            .keyboard = if (keyboard) .{} else null,
            .pad = if (pad) .{} else null,
        }) catch return false;
        return true;
    }

    fn removePhysical(self: *Input, device: *c.struct_libinput_device) void {
        const removed = self.physical.fetchRemove(device) orelse return;
        const pad = removed.value.pad orelse return;
        if (!pad.enabled_once and !pointer_devices.strictEnabled(&self.pointer_settings, device)) return;
        // libinput normally emits releases before removal. If one was not
        // delivered, close only a sequence that this device forwarded.
        const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
        var buttons = pad.forwarded.iterator(.{});
        while (buttons.next()) |code|
            c.seat_button(self.seat, null, 0, time, @intCast(code), 0);
        const handlers = &c.seat_pointer_events;
        var stopped = false;
        inline for (.{ c.WL_POINTER_AXIS_VERTICAL_SCROLL, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL }, 0..) |axis, index| {
            if (pad.axes[index] == .forwarded) {
                handlers.axis_stop.?(self.seat, null, time, axis);
                stopped = true;
            }
        }
        if (stopped) handlers.frame.?(self.seat, null);
    }

    fn typing(self: *Input, seat: *c.struct_libinput_seat, now: u64) bool {
        var devices = self.physical.valueIterator();
        while (devices.next()) |device| {
            if (device.seat != seat) continue;
            if (device.keyboard) |*keyboard| {
                if (keyboard.active(now)) return true;
            }
        }
        return false;
    }

    fn changeDevice(self: *Input, device: ?*c.struct_libinput_device, added: bool) bool {
        if (device) |physical_device| {
            if (added) {
                if (!self.addPhysical(physical_device)) return false;
            } else self.removePhysical(physical_device);
        }
        const delta: i32 = if (added) 1 else -1;
        if (c.libinput_device_has_capability(device, c.LIBINPUT_DEVICE_CAP_KEYBOARD) != 0) {
            if (added) self.held.add(alloc, device) catch return false else self.releaseKeys(device);
            self.keyboards += delta;
        }
        if (c.libinput_device_has_capability(device, c.LIBINPUT_DEVICE_CAP_TOUCH) != 0) {
            if (added) {
                var collision: bool = undefined;
                if (!c.direct_touch_added(&self.touch_settings, device, &collision)) return false;
                self.touches += 1;
                // Cancel active sequences before an ambiguous identity changes their
                // coordinate space. No finger jumps to another screen mid-gesture.
                if (collision) self.cancelTouch();
            } else if (c.direct_touch_removed(&self.touch_settings, device)) {
                self.touches -= 1;
                self.cancelTouch();
            }
        }
        if (c.libinput_device_has_capability(device, c.LIBINPUT_DEVICE_CAP_POINTER) != 0) {
            self.pointers += delta;
            if (!added) {
                c.direct_pointer_removed(&self.pointer_settings, device);
            } else if (!c.direct_pointer_added(&self.pointer_settings, device)) return false;
        }
        note(self.seat.server);
        return self.capabilities();
    }

    // libinput normally releases keys before it removes their keyboard. Finish
    // what it did not, so that no key stays down for the seat or a client.
    fn releaseKeys(self: *Input, device: ?*c.struct_libinput_device) void {
        self.cancelTestKeys(null, false);
        const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
        const left = self.held.remove(device);
        // Losing the keyboard is not a choice of the window that was selected.
        if (left.findFirstSet() != null) switcher.dismiss(self.seat);
        var codes = left.iterator(.{});
        while (codes.next()) |code| self.sendKey(@intCast(code), false, time);
        if (!self.held.any()) state_note.settled(self.seat.server);
    }

    fn key(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_keyboard) void {
        self.cancelTestKeys(null, false);
        const pressed = c.libinput_event_keyboard_get_key_state(event) == c.LIBINPUT_KEY_STATE_PRESSED;
        const code = c.libinput_event_keyboard_get_key(event);
        // Observe real physical key transitions before libinput's seat-wide
        // duplicate-key collapse. This cannot consume a keyboard event.
        if (device) |source| if (self.physical.getPtr(source)) |physical| {
            if (physical.keyboard) |*keyboard|
                keyboard.observe(code, pressed, c.libinput_event_keyboard_get_time_usec(event));
        };
        self.held.observe(device, code, pressed);
        // After the release has been delivered with the keymap of its press.
        defer if (!pressed and !self.held.any()) state_note.settled(self.seat.server);
        if (c.libinput_event_keyboard_get_seat_key_count(event) != @intFromBool(pressed)) return;
        self.sendKey(code, pressed, c.libinput_event_keyboard_get_time(event));
    }

    // Before anyone else, also while locked. Nobody hears of the key.
    fn consoleKey(self: *Input, state: *c.struct_xkb_state, code: u32, pressed: bool) bool {
        if (!pressed) {
            if (code >= key_count or !self.console_keys.isSet(code)) return false;
            self.console_keys.unset(code);
            return true;
        }
        if (self.session == null or code >= key_count) return false;
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_state_key_get_syms(state, code + 8, &syms);
        if (count <= 0) return false;
        const vt = @import("input/console_key.zig").wanted(syms[0..@intCast(count)]) orelse return false;
        self.console_keys.set(code);
        // The seat's own message ends this session's turn, if it comes to that.
        if (c.libseat_switch_session(self.session, vt) < 0) std.log.warn("could not switch to console {d}", .{vt});
        return true;
    }

    fn sendKey(self: *Input, code: u32, pressed: bool, time: u32) void {
        const state = self.state orelse return;
        if (self.consoleKey(state, code, pressed)) return;
        const handlers = &c.seat_keyboard_events;
        handlers.key.?(self.seat, null, 0, time, code, @intFromBool(pressed));
        if (c.xkb_state_update_key(state, code + 8, if (pressed) c.XKB_KEY_DOWN else c.XKB_KEY_UP) == 0) return;
        self.emitModifiers();
    }

    fn cancelTestKeys(self: *Input, caller: ?u64, reset: bool) void {
        if (self.test_dispatching) {
            // A key can itself lock the session. Finish retiring it after
            // the current handler returns; normal focus changes caused by
            // an explicitly injected shortcut retain ordinary seat semantics.
            if (reset) self.test_reset_pending = true;
            return;
        }
        const held = self.test_keys.cancel(caller);
        if (held.findFirstSet() == null) return;
        self.seat.server.*.cancel_test_keys = null;
        switcher.dismiss(self.seat);
        const windows = @import("native_seat_windows.zig");
        windows.dismissXdgMenu(self.seat);
        self.seat.switcher_keys = @splat(0);
        self.seat.xdg_menu_keys = @splat(0);
        self.seat.consumed_escape = false;
        const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
        var codes = held.iterator(.{});
        while (codes.next()) |code| {
            @import("native_seat_input.zig").cancelTestKey(self.seat, time, @intCast(code), !reset);
            if (self.state) |state| _ = c.xkb_state_update_key(state, @as(u32, @intCast(code)) + 8, c.XKB_KEY_UP);
        }
        self.emitModifiers();
        if (!self.held.any()) state_note.settled(self.seat.server);
    }

    fn testKey(self: *Input, caller: u64, code: u32, pressed: bool) !void {
        const seat = self.seat;
        const server: *Server = seat.server;
        const state = self.state orelse return error.Unavailable;
        if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
            server.head_count == 0 or !seat.active or self.keyboards == 0) return error.Unavailable;
        if (self.navigation != null or self.held.any() or self.test_dispatching or (self.test_button != null and self.test_button.?.owner != caller)) return error.Busy;
        try self.test_keys.transition(caller, code, pressed);
        server.cancel_test_keys = testSeatCancel;
        const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
        self.test_dispatching = true;
        c.seat_keyboard_events.key.?(seat, null, 0, time, code, @intFromBool(pressed));
        _ = c.xkb_state_update_key(state, code + 8, if (pressed) c.XKB_KEY_DOWN else c.XKB_KEY_UP);
        // The modifier release can complete an intentionally opened
        // switcher. Keep the dispatch fence until that focus change ends.
        if (!self.test_reset_pending) self.emitModifiers();
        self.test_dispatching = false;
        if (self.test_reset_pending) {
            self.test_reset_pending = false;
            self.cancelTestKeys(null, true);
            server.cancel_test_keys = null;
            self.emitModifiers();
            return error.Unavailable;
        }
        if (self.test_keys.owner == null) {
            server.cancel_test_keys = null;
            state_note.settled(server);
        }
    }

    fn emitModifiers(self: *Input) void {
        const state = self.state orelse return;
        self.seat.server.*.direct_keyboard_group = c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_LOCKED);
        c.seat_keyboard_events.modifiers.?(
            self.seat,
            null,
            0,
            c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED),
            c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_LATCHED),
            c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_LOCKED),
            c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE),
        );
    }

    fn pointer(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_pointer, kind: EventType) void {
        var axes = [2]bool{ true, true };
        if (device) |source| if (self.physical.getPtr(source)) |physical| {
            if (physical.pad) |*pad| {
                const enabled = pointer_devices.strictEnabled(&self.pointer_settings, source);
                pad.enabled_once = pad.enabled_once or enabled;
                const blocked = enabled and self.typing(physical.seat, c.libinput_event_pointer_get_time_usec(event));
                switch (kind) {
                    c.LIBINPUT_EVENT_POINTER_BUTTON => {
                        const pressed = c.libinput_event_pointer_get_button_state(event) == c.LIBINPUT_BUTTON_STATE_PRESSED;
                        if (!pad.button(c.libinput_event_pointer_get_button(event), pressed, blocked)) return;
                    },
                    c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER, c.LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS => {
                        inline for (.{ c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL }, 0..) |axis, index| {
                            axes[index] = c.libinput_event_pointer_has_axis(event, axis) != 0 and
                                pad.axis(index, c.libinput_event_pointer_get_scroll_value(event, axis) != 0, blocked);
                        }
                        if (!axes[0] and !axes[1]) return;
                    },
                    else => if (blocked) return,
                }
            }
        };
        const seat = self.seat;
        const server: *Server = seat.server;
        const dispatch_ns = if (server.cursor_motion_probe != null) @import("platform").clock.monotonicNs() else 0;
        c.touch_interrupt(&seat.touch);
        const time = c.libinput_event_pointer_get_time(event);
        const absolute = switch (kind) {
            c.LIBINPUT_EVENT_POINTER_BUTTON => {
                const pressed = c.libinput_event_pointer_get_button_state(event) == c.LIBINPUT_BUTTON_STATE_PRESSED;
                return c.seat_button(seat, null, 0, time, c.libinput_event_pointer_get_button(event), @intFromBool(pressed));
            },
            c.LIBINPUT_EVENT_POINTER_MOTION => false,
            c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE => true,
            else => return scroll(seat, event, kind, axes),
        };
        const layout = server.logical;
        var x: f64 = undefined;
        var y: f64 = undefined;
        const free = seat.protocols.active == null;
        if (absolute) {
            self.motion.valid = false;
            x = @as(f64, @floatFromInt(layout.x)) + c.libinput_event_pointer_get_absolute_x_transformed(event, @intCast(layout.width));
            y = @as(f64, @floatFromInt(layout.y)) + c.libinput_event_pointer_get_absolute_y_transformed(event, @intCast(layout.height));
        } else {
            const host = server.desktop_input;
            var dx = c.libinput_event_pointer_get_dx(event);
            var dy = c.libinput_event_pointer_get_dy(event);
            const multiplier = host.*.pointer_multiplier.?(host.*.context, dx, dy);
            dx *= multiplier;
            dy *= multiplier;
            c.pointer_relative(seat, c.libinput_event_pointer_get_time_usec(event), dx, dy, c.libinput_event_pointer_get_dx_unaccelerated(event), c.libinput_event_pointer_get_dy_unaccelerated(event));
            motions.direct_motion_begin(&self.motion, free, seat.x, seat.y, dx, dy, &x, &y);
        }
        c.output_clamp(server, &x, &y);
        const requested_x = c.wl_fixed_from_double(x);
        const requested_y = c.wl_fixed_from_double(y);
        c.seat_motion(seat, null, time, requested_x, requested_y);
        // Motion can activate a constraint, so look at it again.
        if (!absolute)
            motions.direct_motion_end(&self.motion, free and seat.protocols.active == null, x, y, requested_x, requested_y, seat.x, seat.y);
        if (self.collecting_probe) {
            self.probe_ns = c.libinput_event_pointer_get_time_usec(event) *| 1000;
            self.probe_count +|= 1;
        }
        if (server.cursor_motion_probe) |probe|
            probe(server, c.libinput_event_pointer_get_time_usec(event) *| 1000, dispatch_ns);
        @import("native_repaint_origin.zig").emit(server, .direct_input_pointer);
    }

    fn touch(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_touch, kind: EventType) void {
        const seat = self.seat;
        const target = &seat.touch;
        const handlers = &c.seat_touch_events;
        if (kind == c.LIBINPUT_EVENT_TOUCH_FRAME) return handlers.frame.?(target, null);
        // A contact ends wherever its device points by now.
        if (kind == c.LIBINPUT_EVENT_TOUCH_CANCEL) return handlers.cancel.?(target, null);
        const time = c.libinput_event_touch_get_time(event);
        const id = c.libinput_event_touch_get_seat_slot(event);
        if (kind == c.LIBINPUT_EVENT_TOUCH_UP) return handlers.up.?(target, null, 0, time, id);
        var mapping: c.struct_touch_mapping = undefined;
        // A preferred connector may be disconnected; the stored preference
        // survives, but this device must not interact with a different display.
        if (!c.direct_touch_mapping(&self.touch_settings, device, seat.server, &mapping)) return c.idle_activity(seat);
        const local_x = c.libinput_event_touch_get_x_transformed(event, @intCast(c.direct_touch_input_width(&mapping)));
        const local_y = c.libinput_event_touch_get_y_transformed(event, @intCast(c.direct_touch_input_height(&mapping)));
        var px: f64 = undefined;
        var py: f64 = undefined;
        c.direct_touch_position(&mapping, local_x, local_y, &px, &py);
        if (!mapping.output) c.output_clamp(seat.server, &px, &py);
        const x = c.wl_fixed_from_double(px);
        const y = c.wl_fixed_from_double(py);
        if (kind == c.LIBINPUT_EVENT_TOUCH_DOWN) {
            handlers.down.?(target, null, 0, time, null, id, x, y);
        } else handlers.motion.?(target, null, time, id, x, y);
    }

    // Publish only a fully admitted gesture. An early return inside an
    // assignment to the optional union can leave its tag set on rejection.
    pub fn beginNavigation(self: *Input, pinch: bool) bool {
        if (self.navigation != null) return false;
        if (pinch) {
            const state = navigation.Pinch.begin(self.seat) orelse return false;
            self.navigation = .{ .pinch = state };
        } else {
            const state = navigation.Swipe.begin(self.seat) orelse return false;
            self.navigation = .{ .swipe = state };
        }
        return true;
    }

    pub fn endNavigation(self: *Input, reason: NavigationEnd) void {
        const active = self.navigation orelse return;
        self.navigation = null;
        self.test_gesture = null;
        self.navigation_device = null;
        switch (active) {
            .swipe => |swipe| if (reason == .cancel) swipe.cancel(self.seat),
            .pinch => |pinch| switch (reason) {
                .cancel, .finish => pinch.finish(self.seat, reason == .cancel),
                .invalid, .retire => pinch.retire(self.seat, reason == .invalid),
            },
        }
    }

    fn gesture(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_gesture, kind: EventType) void {
        const source = device orelse return;
        c.idle_activity(self.seat);
        const pinch = kind == c.LIBINPUT_EVENT_GESTURE_PINCH_BEGIN or kind == c.LIBINPUT_EVENT_GESTURE_PINCH_UPDATE or kind == c.LIBINPUT_EVENT_GESTURE_PINCH_END;
        if (kind == c.LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN or kind == c.LIBINPUT_EVENT_GESTURE_PINCH_BEGIN) {
            self.endNavigation(.cancel);
            const fingers = c.libinput_event_gesture_get_finger_count(event);
            if ((if (pinch) fingers < 2 else fingers != 3) or c.libinput_device_has_capability(source, c.LIBINPUT_DEVICE_CAP_GESTURE) == 0 or
                !strict_dwt.physical(c, source, "ID_INPUT_TOUCHPAD") or strict_dwt.physical(c, source, "ID_INPUT_POINTINGSTICK")) return;
            if (self.physical.getPtr(source)) |physical| {
                if (pointer_devices.strictEnabled(&self.pointer_settings, source) and self.typing(physical.seat, c.libinput_event_gesture_get_time_usec(event))) return;
            }
            if (self.beginNavigation(pinch)) self.navigation_device = source;
            return;
        }
        if (self.navigation_device != source) return;
        const active = if (self.navigation) |*value| value else return;
        if (pinch != (active.* == .pinch)) return;
        if (kind == c.LIBINPUT_EVENT_GESTURE_SWIPE_END or kind == c.LIBINPUT_EVENT_GESTURE_PINCH_END) {
            self.endNavigation(if (c.libinput_event_gesture_get_cancelled(event) != 0) .cancel else .finish);
            return;
        }
        if (self.physical.getPtr(source)) |physical| {
            if (pointer_devices.strictEnabled(&self.pointer_settings, source) and self.typing(physical.seat, c.libinput_event_gesture_get_time_usec(event))) return self.endNavigation(.cancel);
        }
        const ok = switch (active.*) {
            .swipe => |swipe| swipe.update(self.seat, c.libinput_event_gesture_get_dx(event), c.libinput_event_gesture_get_dy(event)),
            .pinch => |*state| state.update(self.seat, c.libinput_event_gesture_get_scale(event)),
        };
        if (!ok) self.endNavigation(.invalid);
    }

    fn handle(self: *Input, event: ?*c.struct_libinput_event) bool {
        // A real device event takes precedence over private input leases.
        if (self.test_gesture != null) self.endNavigation(.cancel);
        if (self.test_button != null) cancelTestButton(self, null, false);
        const kind = c.libinput_event_get_type(event);
        switch (kind) {
            c.LIBINPUT_EVENT_KEYBOARD_KEY, c.LIBINPUT_EVENT_POINTER_BUTTON, c.LIBINPUT_EVENT_TOUCH_DOWN, c.LIBINPUT_EVENT_DEVICE_REMOVED,
            c.LIBINPUT_EVENT_GESTURE_HOLD_BEGIN => self.endNavigation(.cancel),
            else => {},
        }
        switch (kind) {
            c.LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN, c.LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE, c.LIBINPUT_EVENT_GESTURE_SWIPE_END,
            c.LIBINPUT_EVENT_GESTURE_PINCH_BEGIN, c.LIBINPUT_EVENT_GESTURE_PINCH_UPDATE, c.LIBINPUT_EVENT_GESTURE_PINCH_END =>
                self.gesture(c.libinput_event_get_device(event),c.libinput_event_get_gesture_event(event), kind),
            c.LIBINPUT_EVENT_DEVICE_ADDED, c.LIBINPUT_EVENT_DEVICE_REMOVED => return self.changeDevice(c.libinput_event_get_device(event), kind == c.LIBINPUT_EVENT_DEVICE_ADDED),
            c.LIBINPUT_EVENT_KEYBOARD_KEY => self.key(c.libinput_event_get_device(event), c.libinput_event_get_keyboard_event(event)),
            c.LIBINPUT_EVENT_POINTER_MOTION,
            c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE,
            c.LIBINPUT_EVENT_POINTER_BUTTON,
            c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL,
            c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER,
            c.LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS,
            => self.pointer(c.libinput_event_get_device(event), c.libinput_event_get_pointer_event(event), kind),
            c.LIBINPUT_EVENT_TOUCH_DOWN,
            c.LIBINPUT_EVENT_TOUCH_MOTION,
            c.LIBINPUT_EVENT_TOUCH_UP,
            c.LIBINPUT_EVENT_TOUCH_FRAME,
            c.LIBINPUT_EVENT_TOUCH_CANCEL,
            => self.touch(c.libinput_event_get_device(event), c.libinput_event_get_touch_event(event), kind),
            else => {},
        }
        return true;
    }

    fn process(self: *Input) bool {
        if (c.libinput_dispatch(self.context) < 0) return false;
        while (c.libinput_get_event(self.context)) |event| {
            const ok = self.handle(event);
            c.libinput_event_destroy(event);
            if (!ok) return false;
        }
        return true;
    }

    fn start(self: *Input, host: *const c.struct_desktop_host) bool {
        if (host.pointer_info == null or host.pointer_settings == null or host.pointer_multiplier == null or
            host.touch_info == null or host.touch_output == null or
            !host.input_settings.?(host.context, &self.settings)) return false;
        const settings = &self.settings;
        self.arrow = makeArrow(settings) orelse return false;
        const udev = c.udev_new() orelse return false;
        self.context = c.libinput_udev_create_context(&interface, self, udev);
        _ = c.udev_unref(udev);
        if (self.context == null or c.libinput_udev_assign_seat(self.context, c.libseat_seat_name(self.session)) != 0) return false;
        if (!c.pointer_local_init(self.seat)) return false;
        self.seat.cursor.local = true;
        const server: *Server = self.seat.server;
        self.events = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.display), c.libinput_get_fd(self.context), c.WL_EVENT_READABLE, dispatch, self);
        return self.events != null and self.process();
    }
};

fn scroll(seat: *Seat, event: ?*c.struct_libinput_event_pointer, kind: EventType, axes: [2]bool) void {
    const time = c.libinput_event_pointer_get_time(event);
    const wheel = kind == c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL;
    const handlers = &c.seat_pointer_events;
    handlers.axis_source.?(seat, null, switch (kind) {
        c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL => c.WL_POINTER_AXIS_SOURCE_WHEEL,
        c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER => c.WL_POINTER_AXIS_SOURCE_FINGER,
        else => c.WL_POINTER_AXIS_SOURCE_CONTINUOUS,
    });
    inline for (.{
        .{ c.WL_POINTER_AXIS_VERTICAL_SCROLL, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL },
        .{ c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL },
    }, 0..) |pair, index| {
        const axis, const direction = pair;
        if (axes[index] and c.libinput_event_pointer_has_axis(event, direction) != 0) {
            const value = c.libinput_event_pointer_get_scroll_value(event, direction);
            if (wheel)
                handlers.axis_value120.?(seat, null, axis, @intFromFloat(@round(c.libinput_event_pointer_get_scroll_value_v120(event, direction))));
            if (value != 0) {
                handlers.axis.?(seat, null, time, axis, c.wl_fixed_from_double(value));
            } else handlers.axis_stop.?(seat, null, time, axis);
        }
    }
    handlers.frame.?(seat, null);
}

const interface: c.struct_libinput_interface = .{ .open_restricted = openDevice, .close_restricted = closeDevice };

fn openDevice(path: [*c]const u8, flags: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const input: *Input = @ptrCast(@alignCast(data.?));
    const device = alloc.create(Device) catch return -c.ENOMEM;
    device.* = .{};
    device.id = c.libseat_open_device(input.session, path, &device.fd);
    if (device.id < 0) {
        const failure = lastError();
        alloc.destroy(device);
        return -failure;
    }
    c.wl_list_insert(&input.devices, &device.link);
    if (c.fcntl(device.fd, c.F_SETFD, c.FD_CLOEXEC) < 0 or c.fcntl(device.fd, c.F_SETFL, flags & c.O_NONBLOCK) < 0) {
        const failure = lastError();
        input.release(device);
        return -failure;
    }
    return device.fd;
}

fn closeDevice(fd: c_int, data: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(data.?));
    var devices = Devices.init(&input.devices);
    while (devices.next()) |device| if (device.fd == fd) return input.release(device);
}

fn dispatch(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const input: *Input = @ptrCast(@alignCast(data.?));
    if (fd != c.libinput_get_fd(input.context) or mask & (c.WL_EVENT_ERROR | c.WL_EVENT_HANGUP) != 0 or !input.process()) {
        const server: *Server = input.seat.server;
        server.failed = 1;
        c.wl_display_terminate(server.display);
    }
    return 0;
}

fn setKeyboardGroup(context: ?*anyopaque, group: u32) callconv(.c) bool {
    const input: *Input = @ptrCast(@alignCast(context orelse return false));
    const state = input.state orelse return false;
    if (!keyboard_group.change(c, state, group)) return false;
    input.emitModifiers();
    return true;
}

fn refreshPointerSettings(context: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    c.direct_pointers_refresh(&input.pointer_settings);
    // Contacts began in the old coordinates. End them before the next motion.
    if (touch_devices.refresh(&input.touch_settings)) input.cancelTouch();
}

fn refreshKeyboard(context: ?*anyopaque) callconv(.c) bool {
    const input: *Input = @ptrCast(@alignCast(context orelse return false));
    if (input.held.any() or input.test_keys.owner != null or input.test_dispatching) {
        input.seat.server.*.settings_waiting = true;
        return false;
    }
    return input.reloadKeyboard();
}

fn listDevices(context: ?*anyopaque, out: [*c]c.struct_desktop_input_device, capacity: usize) callconv(.c) usize {
    const input: *Input = @ptrCast(@alignCast(context orelse return 0));
    const pointers = pointer_devices.list(&input.pointer_settings, out[0..capacity]);
    return pointers + touch_devices.list(&input.touch_settings, input.seat.server, out[pointers..capacity]);
}

// Absolute motion through the same constraint, focus, drag and repaint path
// as the direct pointer. No device event, cursor-probe sample or relative
// delta is fabricated. The IPC host is the private-fixture authority.
export fn direct_input_test_warp(handle: ?*c.struct_direct_input, caller: u64, requested_x: f64, requested_y: f64) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    if (input.navigation != null) return -3;
    if (input.test_button) |lease| if (lease.owner != caller) return -3;
    const seat = input.seat;
    const server: *Server = seat.server;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
        server.head_count == 0 or !seat.active or !seat.inside or input.pointers == 0 or
        !std.math.isFinite(requested_x) or !std.math.isFinite(requested_y)) return -1;
    c.touch_interrupt(&seat.touch);
    input.motion.valid = false;
    var x = requested_x;
    var y = requested_y;
    c.output_clamp(server, &x, &y);
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    input.test_button_dispatching = true;
    c.seat_motion(seat, null, time, c.wl_fixed_from_double(x), c.wl_fixed_from_double(y));
    @import("native_repaint_origin.zig").emit(server, .pointer_warp);
    input.test_button_dispatching = false;
    if (input.test_button_reset_pending) {
        input.test_button_reset_pending = false;
        cancelTestButton(input, null, true);
        return -1;
    }
    if (input.test_button) |lease| if (!buttonScope(input, lease)) {
        cancelTestButton(input, null, false);
        return -1;
    };
    return if (server.failed == 0) 0 else -1;
}

fn testSeatCancel(context: ?*anyopaque, reset: bool) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    input.cancelTestKeys(null, reset);
}

fn buttonScope(input: *Input, lease: ButtonLease) bool {
    const seat = input.seat;
    const server = seat.server;
    if (seat.buttons != 1 or !seat.active or !seat.inside or server.*.locker != null or server.*.capture_suspended or
        server.*.failed != 0 or !lease.scope(server.*.capture_epoch, server.*.capture_layout_revision)) return false;
    // The real client can consume a valid press to begin a compositor
    // grab. Retain ownership of that exact mapped root; do not require
    // the consumed serial or hover to survive the legitimate transition.
    if (seat.grab.target != null) return lease.root_id != 0 and seat.grab.target.*.map_id == lease.root_id and
        seat.grab.interactive and seat.press_serial == 0 and seat.hover == null;
    if (seat.transfer != null) return lease.target != 0 and @intFromPtr(c.drag_test_origin(seat)) == lease.target and
        seat.press_serial == 0 and seat.hover == null;
    if (seat.xdg_menu_opener_grab) return lease.root_id != 0 and
        (seat.xdg_menu_target == lease.root_id or seat.xdg_menu_target == 0) and seat.press_serial == 0 and seat.hover == null;
    return lease.valid(server.*.capture_epoch, server.*.capture_layout_revision, seat.press_serial, @intFromPtr(seat.hover)) and
        (lease.serial != 0 or seat.hover == null or seat.desktop_grab or seat.panel_grab or seat.dismiss_grab or seat.switcher_pointer_grab);
}

fn cancelTestButton(input: *Input, caller: ?u64, reset: bool) void {
    const lease = input.test_button orelse return;
    if (caller != null and lease.owner != caller.?) return;
    if (input.test_button_dispatching) {
        if (reset) input.test_button_reset_pending = true;
        return;
    }
    input.test_button = null;
    input.seat.server.*.cancel_test_buttons = null;
    if (!reset) c.seat_cancel_test_button(input.seat);
}

fn cancelButtonCallback(context: ?*anyopaque, reset: bool) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    cancelTestButton(input, null, reset);
}

fn holdButton(input: *Input, caller: u64, code: u32, pressed: bool) !void {
    const seat = input.seat;
    const server: *Server = seat.server;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
        server.head_count == 0 or !seat.active or !seat.inside or input.pointers == 0) return error.Unavailable;
    if (input.navigation != null or input.held.any() or input.test_dispatching or input.test_button_dispatching or
        (input.test_keys.owner != null and input.test_keys.owner != caller) or c.touch_active(&seat.touch)) return error.Busy;
    if (pressed) {
        if (input.test_button) |lease| return if (lease.owner == caller and lease.code == code) error.ButtonAlreadyHeld else error.Busy;
        if (seat.buttons != 0 or seat.grab.target != null) return error.Busy;
        input.test_button = try ButtonLease.begin(caller, code, server.capture_epoch, server.capture_layout_revision);
        server.cancel_test_buttons = cancelButtonCallback;
    } else {
        const lease = input.test_button orelse return error.ButtonNotHeld;
        try lease.release(caller, code);
        if (!buttonScope(input, lease)) {
            cancelTestButton(input, null, false);
            return error.Unavailable;
        }
        // A normal owner release consumes the lease before invoking any
        // action on release, so it cannot be mistaken for forced retirement.
        input.test_button = null;
        server.cancel_test_buttons = null;
    }
    input.test_button_dispatching = true;
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    c.seat_button(seat, null, 0, time, code, @intFromBool(pressed));
    input.test_button_dispatching = false;
    if (input.test_button_reset_pending) {
        input.test_button_reset_pending = false;
        cancelTestButton(input, null, true);
        return error.Unavailable;
    }
    if (pressed) {
        if (input.test_button) |*lease| {
            lease.serial = seat.press_serial;
            lease.target = @intFromPtr(seat.hover);
            lease.root_id = if (seat.grab.target != null) seat.grab.target.*.map_id else if (seat.hover != null and seat.hover.*.root != null) seat.hover.*.root.*.map_id else 0;
            if (buttonScope(input, lease.*)) return;
        }
        cancelTestButton(input, null, false);
        return error.Unavailable;
    }
    if (seat.buttons != 0) {
        c.seat_cancel_test_button(seat);
        return error.Unavailable;
    }
}

export fn direct_input_test_button(handle: ?*c.struct_direct_input, caller: u64, code: u32, pressed: bool) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    holdButton(input, caller, code, pressed) catch |err| return switch (err) {
        error.InvalidButton => -2,
        error.Busy => -3,
        error.ButtonAlreadyHeld => -4,
        error.ButtonNotHeld => -5,
        else => -1,
    };
    return 0;
}

export fn direct_input_test_button_close(handle: ?*c.struct_direct_input, caller: u64) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    cancelTestButton(input, caller, input.seat.server.*.locker != null or input.seat.server.*.capture_suspended);
}

// Only the private IPC authority can reach this on a simulated direct seat.
// A different caller's held chord or a physical key/button cannot be mixed
// into the paired click.
export fn direct_input_test_click(handle: ?*c.struct_direct_input, caller: u64, code: u32) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    const seat = input.seat;
    const server: *Server = seat.server;
    if (code < 0x110 or code > 0x117) return -2;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
        server.head_count == 0 or !seat.active or !seat.inside or input.pointers == 0) return -1;
    if (input.navigation != null or input.held.any() or input.test_dispatching or input.test_button != null or seat.buttons != 0 or seat.grab.target != null or
        (input.test_keys.owner != null and input.test_keys.owner != caller) or c.touch_active(&seat.touch)) return -3;
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    input.test_dispatching = true;
    defer {
        input.test_dispatching = false;
        if (input.test_reset_pending) {
            input.test_reset_pending = false;
            input.cancelTestKeys(null, true);
            server.cancel_test_keys = null;
            input.emitModifiers();
        }
    }
    return if (c.seat_test_click(seat, time, code) and !input.test_reset_pending) 0 else -1;
}

export fn direct_input_test_key(handle: ?*c.struct_direct_input, caller: u64, code: u32, pressed: bool) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    input.testKey(caller, code, pressed) catch |err| return switch (err) {
        error.InvalidKey => -2,
        error.Busy => -3,
        error.KeyAlreadyHeld => -4,
        error.KeyNotHeld => -5,
        else => -1,
    };
    return 0;
}

export fn direct_input_test_key_close(handle: ?*c.struct_direct_input, caller: u64) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    input.cancelTestKeys(caller, input.seat.server.*.locker != null or input.seat.server.*.capture_suspended);
}

// The layout changed with the devices running: finish touches begun in the
// old coordinates and keep the pointer on a display.
export fn direct_input_relocated(handle: ?*c.struct_direct_input) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    const seat = input.seat;
    cancelTestButton(input, null, false);
    input.cancelTestKeys(null, false);
    input.endNavigation(.retire);
    if (input.touches != 0) input.cancelTouch();
    if (input.pointers == 0 and input.touches == 0) return;
    input.motion.valid = false;
    var x = c.wl_fixed_to_double(seat.x);
    var y = c.wl_fixed_to_double(seat.y);
    c.output_clamp(seat.server, &x, &y);
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    c.seat_motion(seat, null, time, c.wl_fixed_from_double(x), c.wl_fixed_from_double(y));
}

export fn direct_input_probe_poll(handle: ?*c.struct_direct_input, timeout_ms: c_int, event_ns: *u64, count: *u64) bool {
    const input: *Input = @ptrCast(@alignCast(handle orelse return false));
    event_ns.* = 0;
    count.* = 0;
    var descriptors = [_]c.struct_pollfd{
        .{ .fd = c.libinput_get_fd(input.context), .events = c.POLLIN, .revents = 0 },
        .{ .fd = c.libseat_get_fd(input.session), .events = c.POLLIN, .revents = 0 },
    };
    if (descriptors[0].fd < 0 or descriptors[1].fd < 0) return false;
    const result = c.poll(&descriptors, descriptors.len, timeout_ms);
    const broken = c.POLLERR | c.POLLHUP | c.POLLNVAL;
    if (result < 0 or descriptors[1].revents & broken != 0 or descriptors[0].revents & broken != 0) {
        std.debug.print("clint-overlay-pointer poll failed result={d} input={d} seat={d} errno={d}\n", .{ result, descriptors[0].revents, descriptors[1].revents, lastError() });
        return false;
    }
    if (descriptors[1].revents & c.POLLIN != 0) {
        if (c.libseat_dispatch(input.session, 0) < 0) {
            std.debug.print("clint-overlay-pointer seat dispatch failed errno={d}\n", .{lastError()});
            return false;
        }
        // KMS defers teardown/disable acknowledgement while this probe
        // is active. Never process input after the disable notification.
        if (input.seat.server.*.capture_suspended or input.seat.server.*.failed != 0) {
            std.debug.print("clint-overlay-pointer seat disabled during probe\n", .{});
            return false;
        }
    }
    if (result == 0 or descriptors[0].revents & c.POLLIN == 0) return true;
    input.collecting_probe = true;
    input.probe_ns = 0;
    input.probe_count = 0;
    defer input.collecting_probe = false;
    if (!input.process()) {
        std.debug.print("clint-overlay-pointer libinput dispatch failed\n", .{});
        return false;
    }
    event_ns.* = input.probe_ns;
    count.* = input.probe_count;
    return true;
}

fn retireNavigation(owner: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(owner orelse return));
    input.endNavigation(.retire);
}

export fn direct_input_stop(handle: ?*c.struct_direct_input) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    if (input.seat.server.*.direct_input_owner == @as(?*anyopaque, @ptrCast(input))) {
        input.seat.server.*.direct_input_owner = null;
        input.seat.server.*.cancel_native_navigation = null;
        input.seat.server.*.change_keyboard_group = null;
        input.seat.server.*.refresh_pointer_settings = null;
        input.seat.server.*.refresh_keyboard = null;
        input.seat.server.*.cancel_test_keys = null;
        input.seat.server.*.cancel_test_buttons = null;
        input.seat.server.*.input_devices = null;
    }
    input.endNavigation(.retire);
    cancelTestButton(input, null, false);
    input.cancelTestKeys(null, true);
    if (input.events) |events| _ = c.wl_event_source_remove(events);
    input.keyboards = 0;
    input.pointers = 0;
    input.touches = 0;
    if (input.seat.server.*.publish != null) _ = input.capabilities();
    input.seat.cursor.local = false;
    input.physical.deinit(alloc);
    input.held.deinit(alloc);
    c.direct_pointers_finish(&input.pointer_settings);
    c.direct_touches_finish(&input.touch_settings);
    // Closing the context returns its open devices through closeDevice.
    if (input.context) |context| _ = c.libinput_unref(context);
    var devices = Devices.init(&input.devices);
    while (devices.next()) |device| input.release(device);
    if (input.state) |state| c.xkb_state_unref(state);
    if (input.settings.keymap != null) c.xkb_keymap_unref(@ptrCast(input.settings.keymap));
    if (input.arrow) |arrow| _ = c.pixman_image_unref(arrow);
    alloc.destroy(input);
}

export fn direct_input_start(server: *Server, session: ?*c.struct_libseat) ?*c.struct_direct_input {
    const input = alloc.create(Input) catch return null;
    input.* = .{ .seat = server.seat, .session = session };
    c.wl_list_init(&input.devices);
    const host = server.desktop_input;
    c.direct_pointers_init(&input.pointer_settings, host);
    c.direct_touches_init(&input.touch_settings, host);
    if (host != null and input.start(host)) {
        server.direct_input_owner = input;
        server.cancel_native_navigation = retireNavigation;
        server.change_keyboard_group = setKeyboardGroup;
        server.refresh_pointer_settings = refreshPointerSettings;
        server.refresh_keyboard = refreshKeyboard;
        server.input_devices = listDevices;
        return @ptrCast(input);
    }
    direct_input_stop(@ptrCast(input));
    return null;
}

export fn direct_input_cursor(handle: ?*c.struct_direct_input, head: *const c.struct_output_head, window: ?*c.struct_surface) Cursor {
    const input: *const Input = @ptrCast(@alignCast(handle orelse return .{}));
    if (input.pointers == 0) return .{};
    const seat = input.seat;
    const cursor = &seat.cursor;
    if (!cursor.inside or cursor.hidden) return .{};
    // A window capture cannot reveal another window's pointer or cursor image.
    if (window) |target| {
        var hover = seat.hover;
        while (hover != null and hover.*.parent != null) hover = hover.*.parent;
        if (hover != target) return .{};
    }
    var result: Cursor = .{ .image = input.arrow };
    if (input.arrow_revision != 0) result.stamp.revision = (1 << 63) | input.arrow_revision;
    var x = input.settings.hotspot_x;
    var y = input.settings.hotspot_y;
    var width = input.settings.width;
    var height = input.settings.height;
    if (cursor.image != null) {
        const surface: *c.struct_surface = cursor.image;
        result.image = surface.visual.buffer.*.image;
        if (result.image == null) return .{};
        result.mask = surface.visual.mask;
        result.matrix = &surface.source_matrix;
        result.stamp.revision = cursor.revision;
        c.rediwm_buffer_size(surface.visual.buffer, &width, &height);
        x = cursor.x;
        y = cursor.y;
    }
    if (width <= 0 or height <= 0) return .{};
    var position: c.struct_rediwm_snap = .{
        .x = c.rediwm_node_coordinate(@as(i64, c.wl_fixed_to_int(seat.x)) - x),
        .y = c.rediwm_node_coordinate(@as(i64, c.wl_fixed_to_int(seat.y)) - y),
        .width = width,
        .height = height,
    };
    const origin = if (window) |target| c.window_bounds(target) else head.pixels;
    if (window == null) position = c.output_pixels(head, position);
    position.x = c.rediwm_node_coordinate(@as(i64, position.x) - origin.x);
    position.y = c.rediwm_node_coordinate(@as(i64, position.y) - origin.y);
    if (position.x >= origin.width or position.y >= origin.height or
        position.x <= -position.width or position.y <= -position.height) return .{};
    result.stamp.position = position;
    result.source = .{ .width = width, .height = height };
    return result;
}

export fn direct_cursor_paint(cursor: *const Cursor, target: ?*c.pixman_image_t) bool {
    if (cursor.image == null) return true;
    if (@hasDecl(c, "gpu_materialize")) {
        if (cursor.matrix != null and !c.gpu_materialize(cursor.image)) return false;
    }
    return c.output_blit(cursor.image, cursor.mask, target, cursor.matrix, cursor.source, cursor.stamp.position);
}

// Read the managed seat's own XKB and input ledger rather than guessing
// modifiers from the client's forwarded keys. Nested seats and physical
// button identities without a native ledger are deliberately unsupported.
pub fn inspectInput(handle: *anyopaque, arena: std.mem.Allocator) !@import("ipc/protocol.zig").InputStateResult {
    const input: *Input = @ptrCast(@alignCast(handle));
    const seat = input.seat;
    const state = input.state orelse return error.Unavailable;
    if (!seat.active or (seat.buttons != 0 and input.test_button == null)) return error.Unavailable;
    var codes: HeldKeys.Codes = input.test_keys.keys;
    var keyboards = input.held.keyboards.valueIterator();
    while (keyboards.next()) |keys| codes.setUnion(keys.*);
    var held: std.ArrayList(u32) = .empty;
    var iter = codes.iterator(.{});
    while (iter.next()) |code| try held.append(arena, @intCast(code));
    const buttons = try arena.alloc(u32, if (input.test_button != null) 1 else 0);
    if (input.test_button) |lease| buttons[0] = lease.code;
    const hovered = if (seat.hover != null) seat.hover.*.root else null;
    const focused = if (seat.focus != null) seat.focus.*.root else null;
    return .{
        .pointer_x = c.wl_fixed_to_double(seat.x),
        .pointer_y = c.wl_fixed_to_double(seat.y),
        .pointer_focused_window_id = if (hovered != null and hovered.*.map_id != 0) hovered.*.map_id else null,
        .keyboard_focused_window_id = if (focused != null and focused.*.map_id != 0) focused.*.map_id else null,
        .modifiers = .{
            .ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .super = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .caps_lock = c.xkb_state_mod_name_is_active(state, "Lock", c.XKB_STATE_MODS_LOCKED) > 0,
        },
        .held_buttons = buttons,
        .held_keys = try held.toOwnedSlice(arena),
        .cursor_mode = if (seat.grab.target != null) (if (seat.grab.edges != 0) "resize" else "move") else "passthrough",
        .cursor_source = if (seat.cursor.hidden) "hidden" else if (seat.cursor.image != null) "client" else "default",
        .cursor_name = null,
        .grabbed_window_id = if (seat.grab.target != null and seat.grab.target.*.map_id != 0) seat.grab.target.*.map_id else null,
        .has_active_sequence = input.navigation != null or seat.buttons != 0 or input.test_keys.owner != null or input.held.any() or c.touch_active(&seat.touch),
    };
}

const Stroke = struct { code: u32, shifted: bool };
fn findStroke(state: *c.struct_xkb_state, symbol: u32, shifted: bool) ?Stroke {
    const keymap = c.xkb_state_get_keymap(state);
    const low = @max(9, c.xkb_keymap_min_keycode(keymap));
    const high = @min(key_count + 7, c.xkb_keymap_max_keycode(keymap));
    if (low > high) return null;
    for (low..high + 1) |code| {
        if (c.xkb_state_key_get_one_sym(state, @intCast(code)) == symbol)
            return .{ .code = @intCast(code - 8), .shifted = shifted };
    }
    return null;
}

// Private fixture entry. Resolve the entire bounded sequence under the actual
// active keymap before pressing anything. No clipboard or IME injection.
pub fn inspectType(handle: *anyopaque, caller: u64, text: []const u8, key_name: bool) !void {
    const input: *Input = @ptrCast(@alignCast(handle));
    if (text.len == 0 or text.len > 256) return error.InvalidKey;
    const state = input.state orelse return error.Unavailable;
    if (input.navigation != null or input.held.any() or input.test_keys.owner != null or input.test_button != null or input.seat.buttons != 0 or c.touch_active(&input.seat.touch)) return error.Busy;
    if (c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_EFFECTIVE) != 0) return error.Busy;
    const keymap = c.xkb_state_get_keymap(state);
    const shifted = c.xkb_state_new(keymap) orelse return error.Unavailable;
    defer c.xkb_state_unref(shifted);
    _ = c.xkb_state_update_mask(shifted, 0, 0, 0, 0, 0, input.seat.group);
    const shift = findStroke(state, c.XKB_KEY_Shift_L, false) orelse return error.Unsupported;
    _ = c.xkb_state_update_key(shifted, shift.code + 8, c.XKB_KEY_DOWN);
    var strokes: [256]Stroke = undefined;
    var n: usize = 0;
    if (key_name) {
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidKey;
        var terminated: [257]u8 = undefined;
        @memcpy(terminated[0..text.len], text);
        terminated[text.len] = 0;
        const symbol = c.xkb_keysym_from_name(@ptrCast(&terminated), c.XKB_KEYSYM_CASE_INSENSITIVE);
        if (symbol == c.XKB_KEY_NoSymbol) return error.InvalidKey;
        strokes[0] = findStroke(state, symbol, false) orelse findStroke(shifted, symbol, true) orelse return error.InvalidKey;
        n = 1;
    } else {
        for (text) |byte| {
            // Text semantics are limited to printable ASCII until the native
            // IME/compose path offers a reliable fixture transaction.
            if (byte < 32 or byte > 126) return error.InvalidKey;
            strokes[n] = findStroke(state, byte, false) orelse findStroke(shifted, byte, true) orelse return error.InvalidKey;
            n += 1;
        }
    }
    errdefer input.cancelTestKeys(caller, input.seat.server.*.locker != null or input.seat.server.*.capture_suspended);
    for (strokes[0..n]) |stroke| {
        if (stroke.shifted) try input.testKey(caller, shift.code, true);
        try input.testKey(caller, stroke.code, true);
        try input.testKey(caller, stroke.code, false);
        if (stroke.shifted) try input.testKey(caller, shift.code, false);
    }
}

// One continuous, fixture-only scroll frame through the actual native seat
// listener. Finger streams require their own cancellable ownership and are
// intentionally not synthesized by this bounded operation.
pub fn inspectScroll(handle: *anyopaque, dx: f64, dy: f64) !void {
    const input: *Input = @ptrCast(@alignCast(handle));
    if (!std.math.isFinite(dx) or !std.math.isFinite(dy) or @abs(dx) > 4096 or @abs(dy) > 4096 or (dx == 0 and dy == 0)) return error.InvalidCoordinates;
    const seat = input.seat;
    const server: *Server = seat.server;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or server.head_count == 0 or !seat.active or !seat.inside or input.pointers == 0) return error.Unavailable;
    if (input.navigation != null or input.held.any() or input.test_keys.owner != null or input.test_button != null or seat.buttons != 0 or c.touch_active(&seat.touch)) return error.Busy;
    if (seat.hover == null) {
        const host: *const c.struct_desktop_host = server.desktop_input orelse return error.Unavailable;
        if (!seat.panel_hover or host.menu_open == null or !host.menu_open.?(host.context)) return error.Unavailable;
    }
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    const handlers = &c.seat_pointer_events;
    handlers.axis_source.?(seat, null, c.WL_POINTER_AXIS_SOURCE_CONTINUOUS);
    if (dy != 0) handlers.axis.?(seat, null, time, c.WL_POINTER_AXIS_VERTICAL_SCROLL, c.wl_fixed_from_double(dy));
    if (dx != 0) handlers.axis.?(seat, null, time, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, c.wl_fixed_from_double(dx));
    handlers.frame.?(seat, null);
}
