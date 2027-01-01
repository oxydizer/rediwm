// Physical input for the seat-managed output. libseat owns authorization,
// libinput owns device discovery, and the common seat routes all events.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const motions = @import("native_direct_motion.zig");
const relative_trace = @import("native_relative_trace.zig");
const strict_dwt = @import("input/strict_dwt.zig");
const pointer_devices = @import("native_direct_pointer.zig");
const touch_devices = @import("native_direct_touch.zig");
const state_note = @import("native_state_note.zig");
const note = state_note.changed;
const TestLease = @import("native_test_key_lease.zig").Lease;
const ButtonLease = @import("native_test_button_lease.zig").Lease;
const ScrollLease = @import("native_test_scroll_lease.zig").Lease;
const Kinetic = @import("native_touchpad_physics.zig");
const kinetic_capability = @import("native_touchpad_capability.zig");
const log_kinetic = std.log.scoped(.touchpad_physics);
const HeldKeys = @import("native_held_keys.zig").For(?*c.struct_libinput_device);
const keyboard_group = @import("native_keyboard_group.zig");
const switcher = @import("native_switcher.zig");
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
    // Opt-in experiment tracks the real axes even during DWT suppression;
    // a sequence cannot acquire a new target after its first axis event.
    finger_axes: u2 = 0,
};

const KineticSample = struct {
    device: *c.struct_libinput_device,
    frame: Kinetic.Frame,
    time_ns: u64,
};

const KineticSnapshot = struct {
    scope: Kinetic.Scope,
    target: c.struct_desktop_kinetic_target,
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

const Input = struct {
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
    /// `settings.keymap` for clients to read.
    shared: struct { fd: c_int = -1, size: u32 = 0 } = .{},
    /// The seat still has the layout of an outside keyboard.
    foreign: bool = false,
    arrow: ?*c.pixman_image_t = null,
    // Distinct from a client image's revisions, so a new arrow is uploaded.
    arrow_revision: u64 = 0,
    pictures: @import("native_cursor_pictures.zig") = .{},
    keyboards: i32 = 0,
    /// The devices present at the start have all been read.
    listed: bool = false,
    pointers: i32 = 0,
    touches: i32 = 0,
    // Every keyboard, and the keys down on it whoever consumed them.
    held: HeldKeys = .{},
    gesturing: ?struct { device: ?*c.struct_libinput_device, kind: c.enum_seat_gesture, shell: bool } = null,
    // Keys that asked for a console, until each is up again.
    console_keys: std.StaticBitSet(key_count) = .empty,
    polkit_keys: std.StaticBitSet(key_count) = .empty,
    test_keys: TestLease = .{},
    test_button: ?ButtonLease = null,
    test_scroll: ?ScrollLease = null,
    kinetic: ?Kinetic.Api = null,
    kinetic_global: ?*kinetic_capability.Global = null,
    kinetic_lease: ?Kinetic.Scope = null,
    kinetic_timer: ?*c.struct_wl_event_source = null,
    coast_started_ns: u64 = 0,
    coast_ticks: u32 = 0,
    coast_pixels: f64 = 0,
    kinetic_observed: u32 = 0,
    // Diagnostic proof only: one reason per admitted/raw gesture, bounded per session.
    kinetic_diag_reported: bool = false,
    kinetic_diag_budget: u8 = 64,
    kinetic_diag_continuous_seen: bool = false,
    kinetic_last_observed_ns: u64 = 0,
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

    fn sendKeymap(self: *Input) bool {
        const fd = c.fcntl(self.shared.fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return false;
        c.seat_keyboard_events.keymap.?(self.seat, null, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, self.shared.size);
        return true;
    }

    /// Before anything is typed here: an outside keyboard may have typed last.
    fn ownLayout(self: *Input) void {
        if (self.seat.server.*.leave_outside_layout) |leave| if (leave(self.seat)) {
            self.foreign = true;
        };
        if (!self.foreign or self.state == null) return;
        if (!self.sendKeymap()) return std.log.warn("the real keyboard has no layout: out of file descriptors", .{});
        self.foreign = false;
        self.sendModifiers();
    }

    fn startKeyboard(self: *Input) bool {
        const map: ?*c.struct_xkb_keymap = @ptrCast(self.settings.keymap);
        if (self.seat.server.*.leave_outside_layout) |leave| if (leave(self.seat)) {
            self.foreign = true;
        };
        self.state = c.xkb_state_new(map) orelse return false;
        // Preserve the last confirmed locked layout over VT pauses, output
        // sleep, or removal and replacement of the physical keyboard.
        _ = keyboard_group.change(c, self.state, self.seat.server.*.direct_keyboard_group);
        const text = c.xkb_keymap_get_as_string(map, c.XKB_KEYMAP_FORMAT_TEXT_V1);
        if (text == null) return false;
        defer c.free(text);
        const size = c.strlen(text) + 1;
        const previous = self.shared;
        self.shared = .{ .fd = @import("native_shared_keymap.zig").share(text[0..size]) orelse return false, .size = @intCast(size) };
        if (!self.sendKeymap()) {
            _ = c.close(self.shared.fd);
            self.shared = previous;
            return false;
        }
        if (previous.fd >= 0) _ = c.close(previous.fd);
        self.foreign = false;
        const handlers = &c.seat_keyboard_events;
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
        self.pictures.clear();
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

    fn anyPointer(self: *const Input) bool {
        return self.pointers != 0 or (self.events != null and self.seat.server.*.virtual_pointers != 0);
    }

    /// A virtual one does not wake the keyboard of a locked seat.
    fn anyKeyboard(self: *const Input) bool {
        const server: *Server = self.seat.server;
        return self.keyboards != 0 or (self.events != null and server.virtual_keyboards != 0 and
            (server.locker == null or self.seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD != 0));
    }

    fn capabilities(self: *Input) bool {
        const seat = self.seat;
        const server: *Server = seat.server;
        const old = seat.capabilities;
        var flags: u32 = 0;
        if (self.anyKeyboard()) flags |= c.WL_SEAT_CAPABILITY_KEYBOARD;
        if (self.anyPointer() or self.touches != 0) flags |= c.WL_SEAT_CAPABILITY_POINTER;
        if (self.touches != 0) flags |= c.WL_SEAT_CAPABILITY_TOUCH;
        if (flags == old) return true;
        const lost = old & ~flags;
        const gained = flags & ~old;
        if (lost & c.WL_SEAT_CAPABILITY_TOUCH != 0) c.seat_touch_events.cancel.?(&seat.touch, null);
        if (lost & c.WL_SEAT_CAPABILITY_POINTER != 0) c.seat_pointer_events.leave.?(seat, null, 0, null);
        if (lost & c.WL_SEAT_CAPABILITY_KEYBOARD != 0) {
            if (server.forget_outside_keys) |forget| forget(seat);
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
            } else {
                self.removePhysical(physical_device);
                if (self.gesturing) |running| if (running.device == device) self.endGesture(true);
            }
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
        self.seat.start_tap = 0;
        const host = self.seat.server.*.desktop_input;
        if (host != null) if (host.*.polkit_cancel) |cancel| cancel(host.*.context);
        const left = self.held.remove(device);
        // Losing the keyboard is not a choice of the window that was selected.
        if (left.findFirstSet() != null) switcher.dismiss(self.seat);
        var codes = left.iterator(.{});
        while (codes.next()) |code| self.sendKey(@intCast(code), false, time, false, false);
        if (!self.held.any()) state_note.settled(self.seat.server);
    }

    fn key(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_keyboard) void {
        self.cancelTestKeys(null, false);
        const pressed = c.libinput_event_keyboard_get_key_state(event) == c.LIBINPUT_KEY_STATE_PRESSED;
        const code = c.libinput_event_keyboard_get_key(event);
        var trusted = false;
        // Observe real physical key transitions before libinput's seat-wide
        // duplicate-key collapse. This cannot consume a keyboard event.
        if (device) |source| if (self.physical.getPtr(source)) |physical| {
            if (physical.keyboard) |*keyboard| {
                trusted = if (self.held.down(device, code)) |down| down != pressed else false;
                keyboard.observe(code, pressed, c.libinput_event_keyboard_get_time_usec(event));
            }
        };
        // Inspect each device before the aggregate event is collapsed. A
        // second keyboard holding the same Super invalidates the first tap.
        const genuine = self.held.tapTransition(device, code, pressed);
        self.held.observe(device, code, pressed);
        if (!genuine or c.libinput_event_keyboard_get_seat_key_count(event) != @intFromBool(pressed)) self.seat.start_tap = 0;
        // After the release has been delivered with the keymap of its press.
        defer if (!pressed and !self.held.any()) state_note.settled(self.seat.server);
        if (c.libinput_event_keyboard_get_seat_key_count(event) != @intFromBool(pressed)) return;
        self.sendKey(code, pressed, c.libinput_event_keyboard_get_time(event), genuine, trusted);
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

    fn sendKey(self: *Input, code: u32, pressed: bool, time: u32, genuine: bool, trusted: bool) void {
        const state = self.state orelse return;
        // The aggregate console lease owns both press and final release.
        // Never forward either to a client, XKB or the Start gesture. The
        // physical held-key ledger upstream still prevents a lone-Super
        // candidate while any consumed console key is physically down.
        const server: *Server = self.seat.server;
        const modal = server.locker != null and server.locker.*.origin == c.LOCK_POLKIT;
        if (modal and !trusted and pressed) return;
        if (self.consoleKey(state, code, pressed)) {
            self.seat.start_tap = 0;
            return;
        }
        self.ownLayout();
        const paired = code < key_count and self.polkit_keys.isSet(code);
        // Ctrl+Alt+Shift+U (lock/unlock) or P (change password).
        // Only direct keyboards reach this branch.
        var vault_edge = false;
        if ((code == 22 or code == 25) and pressed and trusted and !paired and self.session != null and
            self.seat.active and server.locker == null and !server.capture_suspended and server.desktop_input != null)
        {
            const host = server.desktop_input;
            if (host.*.vault_shortcut) |shortcut| vault_edge = shortcut(host.*.context, state, code);
        }
        if (modal or paired or vault_edge) {
            self.seat.start_tap = 0;
            if (code >= key_count) return;
            self.polkit_keys.setValue(code, pressed);
            if (modal and pressed and !paired and trusted and self.session != null and
                self.seat.active and !server.capture_suspended and server.guard_view != null)
            {
                c.idle_activity(self.seat);
                const host = server.desktop_input;
                host.*.polkit_key.?(host.*.context, state, code);
            }
        } else {
            // A grid key may arrive with Super still held. The lone-tap
            // predicate deliberately rejects that chord. Only a registered
            // physical transition may supplement it, only inside the grid.
            c.seat_physical_key(self.seat, time, code, @intFromBool(pressed), genuine or (self.seat.xdg_grid and trusted));
        }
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
        if ((pressed and seat.xdg_grid) or self.held.any() or self.test_dispatching or (self.test_button != null and self.test_button.?.owner != caller)) return error.Busy;
        if (self.test_scroll) |lease| {
            if (lease.owner != caller) return error.Busy;
            cancelTestScroll(self, caller, false);
        }
        try self.test_keys.transition(caller, code, pressed);
        server.cancel_test_keys = testSeatCancel;
        const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
        self.ownLayout();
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
        self.ownLayout();
        self.sendModifiers();
    }

    fn sendModifiers(self: *Input) void {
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
        var kinetic_sample: ?KineticSample = null;
        if (device) |source| if (self.physical.getPtr(source)) |physical| {
            if (physical.pad) |*pad| {
                // Read the same libinput finger axes already owned by this
                // seat, not raw contacts, wheel detents, or synthetic input.
                if (self.kinetic != null and kind == c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER) {
                    var values: [2]?f64 = .{ null, null };
                    inline for (.{ c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL }, 0..) |axis, i| {
                        if (c.libinput_event_pointer_has_axis(event, axis) != 0)
                            values[i] = c.libinput_event_pointer_get_scroll_value(event, axis);
                    }
                    const frame = Kinetic.Frame.from(physical.finger_axes, values);
                    physical.finger_axes = frame.after;
                    if (frame.begins()) self.kinetic_diag_reported = false;
                    kinetic_sample = .{ .device = source, .frame = frame, .time_ns = c.libinput_event_pointer_get_time_usec(event) *| 1000 };
                }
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
                        if (!axes[0] and !axes[1]) {
                            if (kinetic_sample != null) {
                                self.kineticRefuse("dwt_axis", 0);
                                self.cancelKinetic();
                            }
                            return;
                        }
                    },
                    else => if (blocked) {
                        if (kind == c.LIBINPUT_EVENT_POINTER_MOTION and relative_trace.interested(self.seat))
                            relative_trace.note(relative_trace.sourceKind(self.seat), "event=strict_dwt_drop time_us={d} touchpad=1", .{c.libinput_event_pointer_get_time_usec(event)});
                        return;
                    },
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
                seat.notification_hardware = true;
                defer seat.notification_hardware = false;
                return c.seat_button(seat, null, 0, time, c.libinput_event_pointer_get_button(event), @intFromBool(pressed));
            },
            c.LIBINPUT_EVENT_POINTER_MOTION => false,
            c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE => true,
            else => {
                if (self.kinetic != null and kind == c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER)
                    return self.kineticScroll(event, axes, kinetic_sample);
                if (kind == c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL and titleWheel(seat, device, event)) return;
                return scroll(seat, event, kind, axes);
            },
        };
        const layout = server.logical;
        var x: f64 = undefined;
        var y: f64 = undefined;
        const free = seat.protocols.active == null;
        if (absolute) {
            self.motion.valid = false;
            if (relative_trace.interested(seat))
                relative_trace.note(.absolute_input, "event=libinput_absolute time_us={d} surface={d} constrained={d}", .{
                    c.libinput_event_pointer_get_time_usec(event), relative_trace.surfaceId(seat.hover), @intFromBool(!free),
                });
            x = @as(f64, @floatFromInt(layout.x)) + c.libinput_event_pointer_get_absolute_x_transformed(event, @intCast(layout.width));
            y = @as(f64, @floatFromInt(layout.y)) + c.libinput_event_pointer_get_absolute_y_transformed(event, @intCast(layout.height));
        } else {
            const host = server.desktop_input;
            const sample_x = c.libinput_event_pointer_get_dx(event);
            const sample_y = c.libinput_event_pointer_get_dy(event);
            if (sample_x != 0 or sample_y != 0) seat.start_tap = 0;
            const multiplier = host.*.pointer_multiplier.?(host.*.context, sample_x, sample_y);
            const dx = sample_x * multiplier;
            const dy = sample_y * multiplier;
            const raw_x = c.libinput_event_pointer_get_dx_unaccelerated(event);
            const raw_y = c.libinput_event_pointer_get_dy_unaccelerated(event);
            const usec = c.libinput_event_pointer_get_time_usec(event);
            if (relative_trace.interested(seat)) {
                const pad = if (device) |source| if (self.physical.getPtr(source)) |physical| physical.pad != null else false else false;
                relative_trace.note(relative_trace.sourceKind(seat), "time_us={d} touchpad={d} surface={d} scale120={d} output_scale120={d} sample_dx={d} sample_dy={d} multiplier={d} dx={d} dy={d} raw_x={d} raw_y={d}", .{ usec, @intFromBool(pad), relative_trace.surfaceId(seat.hover), relative_trace.preferredScale(seat), relative_trace.outputScale(seat), sample_x, sample_y, multiplier, dx, dy, raw_x, raw_y });
            }
            c.pointer_relative(seat, usec, dx, dy, raw_x, raw_y);
            motions.direct_motion_begin(&self.motion, free, seat.x, seat.y, dx, dy, &x, &y);
        }
        c.output_clamp(server, &x, &y);
        const requested_x = c.wl_fixed_from_double(x);
        const requested_y = c.wl_fixed_from_double(y);
        // Test warps and output clamps also have a null parent pointer.
        seat.grid_physical_motion = seat.xdg_grid;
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
        if (!seat.motion_waiting) @import("native_repaint_origin.zig").emit(server, .direct_input_pointer);
    }

    /// The seat has one gesture at a time, from the device that began the last
    /// one, and whoever got the begin keeps it to the end.
    fn gesture(self: *Input, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_gesture, kind: EventType) void {
        const seat = self.seat;
        const time = c.libinput_event_gesture_get_time(event);
        const Step = enum { begin, update, end };
        const what: c.enum_seat_gesture, const step: Step = switch (kind) {
            c.LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN => .{ c.GESTURE_SWIPE, .begin },
            c.LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE => .{ c.GESTURE_SWIPE, .update },
            c.LIBINPUT_EVENT_GESTURE_SWIPE_END => .{ c.GESTURE_SWIPE, .end },
            c.LIBINPUT_EVENT_GESTURE_PINCH_BEGIN => .{ c.GESTURE_PINCH, .begin },
            c.LIBINPUT_EVENT_GESTURE_PINCH_UPDATE => .{ c.GESTURE_PINCH, .update },
            c.LIBINPUT_EVENT_GESTURE_PINCH_END => .{ c.GESTURE_PINCH, .end },
            c.LIBINPUT_EVENT_GESTURE_HOLD_BEGIN => .{ c.GESTURE_HOLD, .begin },
            c.LIBINPUT_EVENT_GESTURE_HOLD_END => .{ c.GESTURE_HOLD, .end },
            else => return,
        };
        const installed = comptime @hasDecl(@import("root"), "Host");
        const strips = if (installed) @import("native_strip_gesture.zig") else {};
        if (step == .begin) {
            seat.start_tap = 0;
            if (what != c.GESTURE_HOLD) c.idle_activity(seat);
            // A palm that rests while its owner types begins nothing.
            if (device) |source| if (self.physical.getPtr(source)) |physical| if (physical.pad != null and
                pointer_devices.strictEnabled(&self.pointer_settings, source) and self.typing(physical.seat, c.libinput_event_gesture_get_time_usec(event))) return;
            // Fingers that rest elsewhere take nothing over; a swipe or pinch does.
            if (what == c.GESTURE_HOLD) if (self.gesturing) |running| if (running.device != device) return;
            self.endGesture(false);
            const fingers = c.libinput_event_gesture_get_finger_count(event);
            var shell = false;
            if (installed) switch (what) {
                c.GESTURE_SWIPE => shell = strips.swipeBegin(seat, fingers),
                c.GESTURE_PINCH => strips.end(seat, false),
                else => {},
            };
            self.gesturing = .{ .device = device, .kind = what, .shell = shell };
            if (!shell) c.gesture_begin(seat, what, time, @intCast(fingers));
            return;
        }
        const running = self.gesturing orelse return;
        if (running.device != device or running.kind != what) return;
        const dx = if (step == .update) c.libinput_event_gesture_get_dx(event) else 0;
        const dy = if (step == .update) c.libinput_event_gesture_get_dy(event) else 0;
        const canceled = step == .end and c.libinput_event_gesture_get_cancelled(event) != 0;
        if (step == .end) self.gesturing = null;
        if (running.shell) {
            if (installed) if (step == .update) strips.swipeUpdate(seat, dx, dy) else strips.swipeEnd(seat, canceled);
            return;
        }
        if (step == .end) return c.gesture_end(seat, time, canceled);
        const pinch = what == c.GESTURE_PINCH;
        c.gesture_update(seat, time, c.wl_fixed_from_double(dx), c.wl_fixed_from_double(dy), c.wl_fixed_from_double(if (pinch) c.libinput_event_gesture_get_scale(event) else 1), c.wl_fixed_from_double(if (pinch) c.libinput_event_gesture_get_angle_delta(event) else 0));
    }

    /// Without the fingers: another gesture came, or (`lost`) its touchpad went.
    /// A strip comes to rest; a client hears that it was cancelled.
    fn endGesture(self: *Input, lost: bool) void {
        const running = self.gesturing orelse return;
        self.gesturing = null;
        if (!running.shell) return c.gesture_end(self.seat, c.frame_time_ms(), true);
        if (comptime @hasDecl(@import("root"), "Host")) @import("native_strip_gesture.zig").swipeEnd(self.seat, lost);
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

    fn handle(self: *Input, event: ?*c.struct_libinput_event) bool {
        // A real device event takes precedence over a private button hold.
        if (self.test_button != null) cancelTestButton(self, null, false);
        if (self.test_scroll != null) cancelTestScroll(self, null, false);
        const kind = c.libinput_event_get_type(event);
        // The deprecated POINTER_AXIS compatibility event accompanies the
        // modern scroll events. It is already ignored by the dispatcher below;
        // do not treat it as a separate physical interruption of a finger lease.
        // All other physical events still revoke the coast as before.
        if (self.kinetic != null and kind != c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER and kind != c.LIBINPUT_EVENT_POINTER_AXIS) {
            if (kind == c.LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS and !self.kinetic_diag_continuous_seen) {
                self.kinetic_diag_continuous_seen = true;
                log_kinetic.info("ignored nonfinger continuous scroll", .{});
            }
            if (self.kinetic_lease != null and self.kinetic_timer == null)
                self.kineticRefuse("intervening_physical_event", @intCast(kind));
            self.cancelKinetic();
        }
        switch (kind) {
            c.LIBINPUT_EVENT_DEVICE_ADDED, c.LIBINPUT_EVENT_DEVICE_REMOVED => {
                const device = c.libinput_event_get_device(event);
                const added = kind == c.LIBINPUT_EVENT_DEVICE_ADDED;
                if (!self.changeDevice(device, added)) return false;
                if (self.listed) self.tellDesktop(device, added);
            },
            c.LIBINPUT_EVENT_KEYBOARD_KEY => self.key(c.libinput_event_get_device(event), c.libinput_event_get_keyboard_event(event)),
            c.LIBINPUT_EVENT_POINTER_MOTION,
            c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE,
            c.LIBINPUT_EVENT_POINTER_BUTTON,
            c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL,
            c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER,
            c.LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS,
            => self.pointer(c.libinput_event_get_device(event), c.libinput_event_get_pointer_event(event), kind),
            c.LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN,
            c.LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE,
            c.LIBINPUT_EVENT_GESTURE_SWIPE_END,
            c.LIBINPUT_EVENT_GESTURE_PINCH_BEGIN,
            c.LIBINPUT_EVENT_GESTURE_PINCH_UPDATE,
            c.LIBINPUT_EVENT_GESTURE_PINCH_END,
            c.LIBINPUT_EVENT_GESTURE_HOLD_BEGIN,
            c.LIBINPUT_EVENT_GESTURE_HOLD_END,
            => self.gesture(c.libinput_event_get_device(event), c.libinput_event_get_gesture_event(event), kind),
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
        // Laying a seam out for every motion that is already in the queue
        // takes longer than the pointer takes to add more of them.
        self.seat.gather_motion = true;
        defer self.seat.gather_motion = false;
        while (c.libinput_get_event(self.context)) |event| {
            switch (c.libinput_event_get_type(event)) {
                c.LIBINPUT_EVENT_POINTER_MOTION, c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE => {},
                // A release or a key finds the seam where the pointer is.
                else => self.settleMotion(),
            }
            const ok = self.handle(event);
            c.libinput_event_destroy(event);
            if (!ok) return false;
        }
        self.settleMotion();
        return true;
    }

    fn settleMotion(self: *Input) void {
        const seat = self.seat;
        if (!seat.motion_waiting) return;
        seat.motion_waiting = false;
        const grab = @import("native_seat_grab.zig");
        if (seat.grab.target != null and grab.gathers(seat)) grab.update(seat);
        @import("native_repaint_origin.zig").emit(seat.server, .direct_input_pointer);
    }

    fn kineticRefuse(self: *Input, reason: []const u8, detail: u64) void {
        if (self.kinetic == null or self.kinetic_diag_reported or self.kinetic_diag_budget == 0) return;
        self.kinetic_diag_reported = true;
        self.kinetic_diag_budget -= 1;
        log_kinetic.info("refuse reason={s} detail={d} observed_frames={d}", .{ reason, detail, self.kinetic_observed });
    }

    fn kineticSnapshot(self: *Input, device: *c.struct_libinput_device) ?KineticSnapshot {
        const seat = self.seat;
        const server: *Server = seat.server;
        const reason: ?[]const u8 = if (self.kinetic == null) "disabled" else if
            (!scrollAvailable(self)) "seat_unavailable" else if (!seat.panel_hover or seat.hover != null) "not_shell_hover" else if
            (seat.buttons != 0 or seat.panel_grab or seat.desktop_grab or seat.grab.target != null or seat.transfer != null) "active_grab" else if
            (seat.protocols.active != null or c.touch_active(&seat.touch)) "constraint_or_touch" else if
            (seat.depressed != 0 or seat.latched != 0 or self.held.any()) "held_key_or_modifier" else if
            (self.test_keys.owner != null or self.test_button != null or self.test_scroll != null or
            self.test_dispatching or self.test_button_dispatching) "private_test_input" else null;
        if (reason) |r| {
            self.kineticRefuse(r, 0);
            return null;
        }
        const physical = self.physical.get(device) orelse {
            self.kineticRefuse("unclassified_device", 0);
            return null;
        };
        if (physical.pad == null) {
            self.kineticRefuse("not_touchpad", 0);
            return null;
        }
        if (pointer_devices.strictEnabled(&self.pointer_settings, device) and
            self.typing(physical.seat, @import("platform").clock.monotonicNs() / 1000)) {
            self.kineticRefuse("strict_dwt", 0);
            return null;
        }
        const host: *const c.struct_desktop_host = server.desktop_input orelse {
            self.kineticRefuse("host_unavailable", 0);
            return null;
        };
        const get = host.panel_kinetic_target orelse {
            self.kineticRefuse("host_target_unavailable", 0);
            return null;
        };
        if (host.panel_kinetic_scroll == null) {
            self.kineticRefuse("host_scroll_unavailable", 0);
            return null;
        }
        var target: c.struct_desktop_kinetic_target = .{};
        if (!get(host.context, &target)) {
            // Diagnostic code on refusal only; never used as a target identity.
            self.kineticRefuse("shell_target_unavailable", target.tree);
            return null;
        }
        return .{
            .scope = .{ .device = @intFromPtr(device), .epoch = server.capture_epoch, .layout = server.capture_layout_revision,
                .popup = target.popup, .tree = target.tree, .geometry = target.geometry, .panel = target.panel, .x = seat.x, .y = seat.y },
            .target = target,
        };
    }

    fn cancelKinetic(self: *Input) void {
        if (self.kinetic_timer == null and self.kinetic_lease == null) return;
        if (self.kinetic_timer) |timer| {
            self.kinetic_timer = null;
            _ = c.wl_event_source_remove(timer);
            log_kinetic.info("coast_end ticks={d} pixels={d}", .{ self.coast_ticks, self.coast_pixels });
        }
        if (self.kinetic_lease != null) {
            self.kinetic_lease = null;
            if (self.kinetic) |*api| api.reset(api.state);
        }
        self.kinetic_observed = 0;
        self.kinetic_last_observed_ns = 0;
    }

    fn armKinetic(self: *Input) void {
        const timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(self.seat.server.*.display), kineticTick, self) orelse {
            self.cancelKinetic();
            return;
        };
        self.kinetic_timer = timer;
        self.coast_started_ns = @import("platform").clock.monotonicNs();
        self.coast_ticks = 0;
        self.coast_pixels = 0;
        if (c.wl_event_source_timer_update(timer, 16) < 0) return self.cancelKinetic();
        log_kinetic.info("coast_begin observed_frames={d} panel={d}", .{ self.kinetic_observed, if (self.kinetic_lease) |lease| lease.panel else 0 });
    }

    fn kineticScroll(self: *Input, event: ?*c.struct_libinput_event_pointer, axes: [2]bool, sample: ?KineticSample) void {
        const sc = sample orelse {
            self.kineticRefuse("unclassified_finger_source", 0);
            self.cancelKinetic();
            return scroll(self.seat, event, c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER, axes);
        };
        const before = if (sc.frame.admitted(axes)) self.kineticSnapshot(sc.device) else blk: {
            self.kineticRefuse("axis_not_admitted", 0);
            break :blk null;
        };
        if (sc.frame.begins()) {
            self.cancelKinetic();
            if (before) |live| {
                self.kinetic_lease = live.scope;
                if (self.kinetic) |*api| api.reset(api.state);
            }
        } else if (self.kinetic_lease) |lease| {
            if (before == null or !lease.matches(before.?.scope) or sc.frame.before == 0 or self.kinetic_timer != null) {
                self.kineticRefuse("scope_changed_before_live_scroll", 0);
                self.cancelKinetic();
            }
        }
        // Original live routing, metadata, axis stop and frame. These calls
        // occur once, synchronously, even when no experimental target exists.
        scroll(self.seat, event, c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER, axes);
        const lease = self.kinetic_lease orelse return;
        const old = before orelse return self.cancelKinetic();
        const live = self.kineticSnapshot(sc.device) orelse return self.cancelKinetic();
        if (!lease.matches(old.scope) or !lease.matches(live.scope)) {
            self.kineticRefuse("scope_changed_after_live_scroll", 0);
            return self.cancelKinetic();
        }
        const api = if (self.kinetic) |*value| value else return self.cancelKinetic();
        const dy = live.target.offset - old.target.offset;
        if (dy != 0 and std.math.isFinite(dy)) {
            // The owned panel consumes only the vertical axis. Observe the logical
            // pixels it actually moved, once after the entire finger frame.
            api.observe(api.state, sc.time_ns, 0, dy);
            self.kinetic_observed +|= 1;
            self.kinetic_last_observed_ns = sc.time_ns;
        } else if (sc.frame.values[0] != null and sc.frame.values[0].? != 0) {
            self.kineticRefuse("live_scroll_did_not_move", 0);
            return self.cancelKinetic();
        }
        if (sc.frame.ends()) {
            const now = @import("platform").clock.monotonicNs();
            const status = if (self.kinetic_observed != 0) api.end(api.state, now) else 0;
            if (self.kinetic_diag_budget != 0 and !self.kinetic_diag_reported) {
                self.kinetic_diag_reported = true;
                self.kinetic_diag_budget -= 1;
                log_kinetic.info("model_end status={d} observed_frames={d} age_ns={d}", .{ status, self.kinetic_observed, now -| self.kinetic_last_observed_ns });
            }
            if (status != 1) return self.cancelKinetic();
            self.armKinetic();
        }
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
        // Globals outlive a console switch, which starts input again.
        if (!self.seat.protocols.local and !c.cursor_local_init(&self.seat.cursor)) return false;
        if (!self.seat.protocols.local and !c.gestures_init(self.seat)) return false;
        if (!c.pointer_local_init(self.seat)) return false;
        self.seat.cursor.local = true;
        const server: *Server = self.seat.server;
        self.events = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.display), c.libinput_get_fd(self.context), c.WL_EVENT_READABLE, dispatch, self);
        if (self.events == null or !self.capabilities() or !self.process()) return false;
        self.listed = true;
        return true;
    }

    /// Hardware a person plugs in, not a lid switch. Observes only.
    fn tellDesktop(self: *Input, device: ?*c.struct_libinput_device, added: bool) void {
        const host = self.seat.server.*.desktop_input;
        if (host == null) return;
        const heard = host.*.device_changed orelse return;
        inline for (.{ c.LIBINPUT_DEVICE_CAP_KEYBOARD, c.LIBINPUT_DEVICE_CAP_POINTER, c.LIBINPUT_DEVICE_CAP_TOUCH, c.LIBINPUT_DEVICE_CAP_TABLET_TOOL, c.LIBINPUT_DEVICE_CAP_TABLET_PAD }) |capability|
            if (c.libinput_device_has_capability(device, capability) != 0) return heard(host.*.context, added);
    }
};

fn titleWheel(seat: *Seat, device: ?*c.struct_libinput_device, event: ?*c.struct_libinput_event_pointer) bool {
    if (comptime !@hasDecl(@import("root"), "Host")) return false;
    const axis = c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL;
    if (c.libinput_event_pointer_has_axis(event, axis) == 0) return false;
    const steps = c.libinput_event_pointer_get_scroll_value_v120(event, axis);
    // The wheel's physical direction, even where scrolling is inverted.
    const inverted = c.libinput_device_config_scroll_get_natural_scroll_enabled(device) != 0;
    return @import("native_title_wheel.zig").turn(seat, c.libinput_event_pointer_get_time(event), if (inverted) -steps else steps);
}

fn scroll(seat: *Seat, event: ?*c.struct_libinput_event_pointer, kind: EventType, axes: [2]bool) void {
    const time = c.libinput_event_pointer_get_time(event);
    const wheel = kind == c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL;
    if (comptime @hasDecl(@import("root"), "Host")) if (kind == c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER) {
        var way = [2]f64{ 0, 0 };
        inline for (.{ c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL }, 0..) |axis, index| {
            if (axes[index] and c.libinput_event_pointer_has_axis(event, axis) != 0) way[index] = c.libinput_event_pointer_get_scroll_value(event, axis);
        }
        if (@import("native_strip_gesture.zig").finger(seat, way[1], way[0])) {
            if (way[0] != 0 or way[1] != 0) seat.start_tap = 0;
            return c.idle_activity(seat);
        }
    };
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

fn kineticTick(context: ?*anyopaque) callconv(.c) c_int {
    const input: *Input = @ptrCast(@alignCast(context orelse return 0));
    const lease = input.kinetic_lease orelse {
        input.cancelKinetic();
        return 0;
    };
    const now = @import("platform").clock.monotonicNs();
    // Independent host bound: never trust a test library to run indefinitely.
    if (now -| input.coast_started_ns >= 4 * std.time.ns_per_s or input.coast_ticks >= 256) {
        input.cancelKinetic();
        return 0;
    }
    const device: *c.struct_libinput_device = @ptrFromInt(lease.device);
    const live = input.kineticSnapshot(device) orelse {
        input.cancelKinetic();
        return 0;
    };
    if (!lease.matches(live.scope)) {
        input.cancelKinetic();
        return 0;
    }
    const api = if (input.kinetic) |*value| value else {
        input.cancelKinetic();
        return 0;
    };
    var dx: f64 = 0;
    var dy: f64 = 0;
    const status = api.tick(api.state, now, &dx, &dy);
    if (!Kinetic.validTick(status, dx, dy)) {
        input.cancelKinetic();
        return 0;
    }
    input.coast_ticks += 1;
    if (dy != 0) {
        const server: *Server = input.seat.server;
        const host: *const c.struct_desktop_host = server.desktop_input;
        // Directly mutate only the same retained shell viewport. Never
        // manufacture a seat axis, frame, input activity, or client event.
        if (!host.panel_kinetic_scroll.?(host.context, &live.target, dy)) {
            input.cancelKinetic();
            return 0;
        }
        c.desktop_changed(server);
        const after = input.kineticSnapshot(device) orelse {
            input.cancelKinetic();
            return 0;
        };
        if (!lease.matches(after.scope)) {
            input.cancelKinetic();
            return 0;
        }
        const applied = after.target.offset - live.target.offset;
        input.coast_pixels += applied;
        if (@abs(applied - dy) > 0.125) {
            input.cancelKinetic();
            return 0;
        }
    }
    if (status != 1 or input.kinetic_timer == null or c.wl_event_source_timer_update(input.kinetic_timer, 16) < 0)
        input.cancelKinetic();
    return 0;
}

fn cancelKineticCallback(context: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    if (input.kinetic_lease != null and input.kinetic_timer == null) input.kineticRefuse("seat_scroll_reset", 0);
    input.cancelKinetic();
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
    input.cancelKinetic();
    const state = input.state orelse return false;
    if (!keyboard_group.change(c, state, group)) return false;
    input.emitModifiers();
    return true;
}

fn refreshPointerSettings(context: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    input.cancelKinetic();
    c.direct_pointers_refresh(&input.pointer_settings);
    // Contacts began in the old coordinates. End them before the next motion.
    if (touch_devices.refresh(&input.touch_settings)) input.cancelTouch();
}

fn ownLayout(context: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    input.ownLayout();
}

fn keysDown(context: ?*anyopaque) callconv(.c) bool {
    const input: *Input = @ptrCast(@alignCast(context orelse return false));
    return input.held.any() or input.test_keys.owner != null or input.test_dispatching;
}

fn devicesChanged(context: ?*anyopaque) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    _ = input.capabilities();
}

fn refreshKeyboard(context: ?*anyopaque) callconv(.c) bool {
    const input: *Input = @ptrCast(@alignCast(context orelse return false));
    input.cancelKinetic();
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
    input.cancelKinetic();
    if (input.test_button) |lease| if (lease.owner != caller) return -3;
    if (input.test_scroll) |lease| {
        if (lease.owner != caller) return -3;
        cancelTestScroll(input, caller, false);
    }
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
    if (input.test_scroll) |lease| {
        if (lease.owner != caller) return error.Busy;
        cancelTestScroll(input, caller, false);
    }
    if (input.held.any() or input.test_dispatching or input.test_button_dispatching or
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
    input.cancelKinetic();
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
    input.cancelKinetic();
    const seat = input.seat;
    const server: *Server = seat.server;
    if (code < 0x110 or code > 0x117) return -2;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
        server.head_count == 0 or !seat.active or !seat.inside or input.pointers == 0) return -1;
    if (input.test_scroll) |lease| {
        if (lease.owner != caller) return -3;
        cancelTestScroll(input, caller, false);
    }
    if (input.held.any() or input.test_dispatching or input.test_button != null or seat.buttons != 0 or seat.grab.target != null or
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

fn scrollScope(input: *Input) @import("native_test_scroll_lease.zig").Scope {
    const seat = input.seat;
    const server: *Server = seat.server;
    return .{
        .epoch = server.capture_epoch,
        .layout = server.capture_layout_revision,
        .target = @intFromPtr(seat.hover),
        .mapping = if (seat.hover != null) seat.hover.*.map_id else 0,
        .panel = seat.panel_hover,
    };
}

fn scrollAvailable(input: *Input) bool {
    const seat = input.seat;
    const server: *Server = seat.server;
    return server.failed == 0 and !server.capture_suspended and server.locker == null and server.publish != null and
        server.head_count != 0 and seat.active and seat.inside and input.pointers != 0;
}

fn cancelTestScroll(input: *Input, caller: ?u64, reset: bool) void {
    const lease = input.test_scroll orelse return;
    if (caller != null and caller.? != lease.owner) return;
    input.test_scroll = null;
    input.seat.server.*.cancel_test_scroll = null;
    if (reset or !scrollAvailable(input) or !lease.matches(scrollScope(input))) return;
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    c.seat_test_scroll(input.seat, time, 0, 0, true, true);
}

fn cancelScrollCallback(context: ?*anyopaque, reset: bool) callconv(.c) void {
    const input: *Input = @ptrCast(@alignCast(context orelse return));
    cancelTestScroll(input, null, reset);
}

export fn direct_input_test_scroll_close(handle: ?*c.struct_direct_input, caller: u64) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    cancelTestScroll(input, caller, false);
}

export fn direct_input_test_scroll(handle: ?*c.struct_direct_input, caller: u64, dx: f64, dy: f64, finger: bool) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    input.cancelKinetic();
    const seat = input.seat;
    const server: *Server = seat.server;
    const wire = @import("native_test_scroll_lease.zig");
    if (!wire.validDelta(dx) or !wire.validDelta(dy)) return -2;
    if (!scrollAvailable(input)) {
        cancelTestScroll(input, null, true);
        return -1;
    }
    if (input.held.any() or input.test_dispatching or input.test_button_dispatching or input.test_button != null or seat.buttons != 0 or
        seat.grab.target != null or seat.transfer != null or c.touch_active(&seat.touch) or
        (input.test_keys.owner != null and input.test_keys.owner != caller)) return -3;
    const ending = finger and dx == 0 and dy == 0;
    // An old caller must not send a stop to a new client after revocation.
    if (ending and input.test_scroll == null) return -1;
    if (input.test_scroll) |lease| {
        if (lease.owner != caller) return -3;
        if (!lease.matches(scrollScope(input))) {
            cancelTestScroll(input, caller, true);
            return -1;
        }
        if (!finger) cancelTestScroll(input, caller, false);
    }
    const fixed_x = c.wl_fixed_from_double(dx);
    const fixed_y = c.wl_fixed_from_double(dy);
    if (!ending and fixed_x == 0 and fixed_y == 0) return 0;
    const scope = scrollScope(input);
    if (finger and !wire.supportsFinger(scope)) return -1;
    if (finger and !ending) {
        input.test_scroll = .{ .owner = caller, .scope = scope };
        server.cancel_test_scroll = cancelScrollCallback;
    } else if (ending) {
        input.test_scroll = null;
        server.cancel_test_scroll = null;
    }
    const time: u32 = @truncate(@import("platform").clock.monotonicNs() / std.time.ns_per_ms);
    c.seat_test_scroll(seat, time, fixed_x, fixed_y, finger, ending);
    if (!scrollAvailable(input) or !std.meta.eql(scope, scrollScope(input))) {
        cancelTestScroll(input, caller, true);
        return -1;
    }
    return 0;
}

export fn direct_input_test_key(handle: ?*c.struct_direct_input, caller: u64, code: u32, pressed: bool) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    input.cancelKinetic();
    input.testKey(caller, code, pressed) catch |err| return switch (err) {
        error.InvalidKey => -2,
        error.Busy => -3,
        error.KeyAlreadyHeld => -4,
        error.KeyNotHeld => -5,
        else => -1,
    };
    return 0;
}


// One named key or a bounded ASCII text sequence. All symbol lookups and
// lease conflicts are checked before the first event. Every transition
// still goes through testKey, including temporary Shift and its release.
fn testTyping(input: *Input, caller: u64, bytes: []const u8, text_mode: bool) !void {
    const keys = @import("native_test_typing.zig");
    const seat = input.seat;
    const server: *Server = seat.server;
    const state = input.state orelse return error.Unavailable;
    if (server.failed != 0 or server.capture_suspended or server.locker != null or server.publish == null or
        server.head_count == 0 or !seat.active or input.keyboards == 0) return error.Unavailable;
    if (input.held.any() or input.test_dispatching or input.test_button != null or
        (input.test_keys.owner != null and input.test_keys.owner != caller)) return error.Busy;
    if (text_mode) {
        if (bytes.len > keys.max_text or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidText;
        // Text is not a shortcut. Never borrow a held chord or sticky
        // depressed/latched modifiers from another request.
        if (input.test_keys.owner != null or c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED) != 0 or
            c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_LATCHED) != 0) return error.Busy;
    }
    const map = c.xkb_state_get_keymap(state) orelse return error.Unavailable;
    _ = c.xkb_keymap_ref(map);
    defer c.xkb_keymap_unref(map);
    const group = c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE);
    const may_shift = !input.test_keys.keys.isSet(keys.shift_code) and !input.test_keys.keys.isSet(54);
    const strokes = try alloc.alloc(keys.Stroke, if (text_mode) bytes.len else 1);
    defer alloc.free(strokes);
    if (text_mode) {
        var cache: [128]?keys.Stroke = @splat(null);
        for (bytes, strokes) |byte, *stroke| {
            if (byte >= cache.len) return error.UnsupportedCharacter;
            if (cache[byte] == null) cache[byte] = keys.textByte(c, state, byte) orelse return error.UnsupportedCharacter;
            stroke.* = cache[byte].?;
        }
    } else {
        const symbol = keys.named(c, bytes);
        strokes[0] = keys.resolve(c, state, symbol, may_shift) orelse
            (if (!may_shift) keys.baseNamed(c, state, symbol) else null) orelse return error.UnknownKey;
    }
    var lease = input.test_keys;
    for (strokes) |stroke| {
        if (stroke.shift) try lease.transition(caller, keys.shift_code, true);
        try lease.transition(caller, stroke.code, true);
        try lease.transition(caller, stroke.code, false);
        if (stroke.shift) try lease.transition(caller, keys.shift_code, false);
    }
    const epoch = server.capture_epoch;
    const focus = seat.focus;
    // Once dispatch starts any failure must retire this caller's lease.
    // Existing testKey handles lock and VT reset without forwarding releases.
    errdefer input.cancelTestKeys(caller, server.locker != null or server.capture_suspended);
    for (strokes) |stroke| {
        const current = input.state orelse return error.Unavailable;
        if (c.xkb_state_get_keymap(current) != map or c.xkb_state_serialize_layout(current, c.XKB_STATE_LAYOUT_EFFECTIVE) != group or
            server.capture_epoch != epoch or (text_mode and seat.focus != focus)) return error.Unavailable;
        if (stroke.shift) try input.testKey(caller, keys.shift_code, true);
        try input.testKey(caller, stroke.code, true);
        try input.testKey(caller, stroke.code, false);
        if (stroke.shift) try input.testKey(caller, keys.shift_code, false);
    }
}

export fn direct_input_test_typing(handle: ?*c.struct_direct_input, caller: u64, bytes: [*c]const u8, len: usize, text_mode: bool) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    input.cancelKinetic();
    if (bytes == null and len != 0) return -1;
    const value = if (len == 0) "" else bytes[0..len];
    testTyping(input, caller, value, text_mode) catch |err| return switch (err) {
        error.UnknownKey => -2,
        error.Busy => -3,
        error.KeyAlreadyHeld => -4,
        error.KeyNotHeld => -5,
        error.UnsupportedCharacter => -6,
        error.InvalidText => -7,
        else => -1,
    };
    return 0;
}

export fn direct_input_test_key_close(handle: ?*c.struct_direct_input, caller: u64) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    input.cancelTestKeys(caller, input.seat.server.*.locker != null or input.seat.server.*.capture_suspended);
}

// A read of the exact private test lease. Never enumerate input.held,
// seat.keys, physical touch state or another caller's synthetic chord.
export fn direct_input_test_held(handle: ?*c.struct_direct_input, caller: u64, keys: [*c]u32, capacity: usize, button: [*c]u32) c_int {
    const input: *Input = @ptrCast(@alignCast(handle orelse return -1));
    const seat = input.seat;
    const server = seat.server;
    if (keys == null or button == null or capacity > TestLease.Codes.bit_length or
        server.*.failed != 0 or server.*.capture_suspended or server.*.locker != null or
        server.*.publish == null or !seat.active or input.test_dispatching or input.test_button_dispatching) return -1;
    button.* = 0;
    const count = input.test_keys.readHeld(caller, keys[0..capacity]) catch return -1;
    if (input.test_button) |lease| {
        if (lease.owner == caller and buttonScope(input, lease)) button.* = lease.code;
    }
    return @intCast(count);
}

// The layout changed with the devices running: finish touches begun in the
// old coordinates and keep the pointer on a display.
export fn direct_input_relocated(handle: ?*c.struct_direct_input) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    input.cancelKinetic();
    const seat = input.seat;
    cancelTestButton(input, null, false);
    cancelTestScroll(input, null, false);
    input.cancelTestKeys(null, false);
    if (input.touches != 0) input.cancelTouch();
    if (!input.anyPointer() and input.touches == 0) return;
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

export fn direct_input_stop(handle: ?*c.struct_direct_input) void {
    const input: *Input = @ptrCast(@alignCast(handle orelse return));
    if (input.seat.server.*.direct_input_owner == @as(?*anyopaque, @ptrCast(input))) {
        input.seat.server.*.direct_input_owner = null;
        input.seat.server.*.change_keyboard_group = null;
        input.seat.server.*.refresh_pointer_settings = null;
        input.seat.server.*.refresh_keyboard = null;
        input.seat.server.*.cancel_test_keys = null;
        input.seat.server.*.cancel_test_buttons = null;
        input.seat.server.*.cancel_test_scroll = null;
        input.seat.server.*.cancel_kinetic_scroll = null;
        input.seat.server.*.input_devices = null;
        input.seat.server.*.devices_changed = null;
        input.seat.server.*.own_layout = null;
        input.seat.server.*.keys_down = null;
    }
    if (input.kinetic_global) |global| global.destroy();
    input.kinetic_global = null;
    input.cancelKinetic();
    if (input.kinetic) |*api| api.deinit();
    input.kinetic = null;
    cancelTestButton(input, null, false);
    cancelTestScroll(input, null, true);
    input.cancelTestKeys(null, true);
    if (input.events) |events| _ = c.wl_event_source_remove(events);
    input.events = null;
    input.seat.start_tap = 0;
    input.endGesture(true);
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
    if (input.shared.fd >= 0) _ = c.close(input.shared.fd);
    if (input.arrow) |arrow| _ = c.pixman_image_unref(arrow);
    input.pictures.clear();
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
        server.change_keyboard_group = setKeyboardGroup;
        server.refresh_pointer_settings = refreshPointerSettings;
        server.refresh_keyboard = refreshKeyboard;
        server.input_devices = listDevices;
        server.devices_changed = devicesChanged;
        server.own_layout = ownLayout;
        server.keys_down = keysDown;
        @import("native_outside_keyboard.zig").install(server);
        if (std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS")) |path| {
            input.kinetic = Kinetic.Api.open(std.mem.span(path)) catch |err| blk: {
                log_kinetic.warn("disabled: {t}", .{err});
                break :blk null;
            };
            if (input.kinetic != null) {
                server.cancel_kinetic_scroll = cancelKineticCallback;
                if (@import("touchpad_momentum").advertisePhysical(session != null, server.test_fixture_card != null, true))
                    input.kinetic_global = kinetic_capability.create(server.display) catch |err| blk: {
                        log_kinetic.warn("client capability unavailable: {t}", .{err});
                        break :blk null;
                    };
                log_kinetic.info("enabled: physical finger scroll, Start results and notification center list", .{});
            }
        }
        return @ptrCast(input);
    }
    direct_input_stop(@ptrCast(input));
    return null;
}

export fn direct_input_cursor(handle: ?*c.struct_direct_input, head: *const c.struct_output_head, window: ?*c.struct_surface) Cursor {
    const input: *Input = @ptrCast(@alignCast(handle orelse return .{}));
    if (!input.anyPointer()) return .{};
    const seat = input.seat;
    const cursor = &seat.cursor;
    if (!cursor.inside or cursor.hidden) return .{};
    // A window capture cannot reveal another window's pointer or cursor image.
    if (window) |target| {
        var hover = seat.hover;
        while (hover != null and hover.*.parent != null) hover = hover.*.parent;
        if (hover != target) return .{};
    }
    if (cursor.image == null) {
        const scale = if (window == null) head.mode.scale else c.SCALE_UNIT;
        if (input.pictures.get(seat.server.*.desktop_input, cursor.shape, scale)) |picture| {
            const revision = (1 << 63) | (input.arrow_revision << 32) | (@as(u64, scale) << 8) | cursor.shape;
            const result = picture.place(revision, seat, if (window) |target| c.window_bounds(target) else head.box, if (window == null) head.pixels else null);
            const trace = @import("native_cursor_trace.zig");
            if (window == null and result.image != null and trace.active()) trace.record("image_sample", "source=theme revision={d} logical_size={d}x{d} physical_size={d}x{d} hotspot={d},{d}", .{
                result.stamp.revision, picture.source.width, picture.source.height, result.stamp.position.width, result.stamp.position.height, picture.source.hotspot_x, picture.source.hotspot_y,
            });
            return result;
        }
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
    if (window == null) {
        // The cursor is a fixed sprite, not adjacent scene rectangles.
        // Rounding both edges would vary its physical dimensions on a
        // fractional output and upload a new hardware cursor on movement.
        const geometry = @import("native_cursor_geometry.zig");
        const horizontal = geometry.axis(c.wl_fixed_to_int(seat.x), head.box.x, head.box.width, head.pixels.width, x, width);
        const vertical = geometry.axis(c.wl_fixed_to_int(seat.y), head.box.y, head.box.height, head.pixels.height, y, height);
        position = .{ .x = horizontal.origin, .y = vertical.origin, .width = horizontal.size, .height = vertical.size };
    } else {
        position.x = c.rediwm_node_coordinate(@as(i64, position.x) - origin.x);
        position.y = c.rediwm_node_coordinate(@as(i64, position.y) - origin.y);
    }
    if (position.width <= 0 or position.height <= 0) return .{};
    if (position.x >= origin.width or position.y >= origin.height or
        position.x <= -position.width or position.y <= -position.height) return .{};
    result.stamp.position = position;
    result.source = .{ .width = width, .height = height };
    const trace = @import("native_cursor_trace.zig");
    if (window == null and trace.active()) trace.record("image_sample", "source={s} revision={d} logical_size={d}x{d} physical_size={d}x{d} hotspot={d},{d}", .{
        if (cursor.image != null) "client" else "fallback", result.stamp.revision, width, height, position.width, position.height, x, y,
    });
    return result;
}

export fn direct_cursor_paint(cursor: *const Cursor, target: ?*c.pixman_image_t) bool {
    if (cursor.image == null) return true;
    if (@hasDecl(c, "gpu_materialize")) {
        if (cursor.matrix != null and !c.gpu_materialize(cursor.image)) return false;
    }
    return c.output_blit(cursor.image, cursor.mask, target, cursor.matrix, cursor.source, cursor.stamp.position);
}
