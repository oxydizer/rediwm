//! Keyboard and aggregate pointer exclusion. The linked seat replay owns the only instance.
//! No event here authorizes input or supplies text to a conversation.
const c = @import("native_scene");
const Seat = c.struct_seat;
const Lease = @This();
const Mouse = struct { token: u64 = 0, held: u8 = 0 };
const focus = @import("native_seat_focus.zig");

owner: ?*Seat = null,
serial: u64 = 0,
draining: bool = false,
uncertain: bool = false,
buttons: u8 = 0,
// Drain barrier only. The direct input map owns every device/code pair.
pad_busy: bool = false,
mice: [8]Mouse = @splat(.{}),

pub inline fn current(seat: *Seat) ?*Lease {
    const root = @import("root");
    if (comptime @hasDecl(root, "polkit_keys")) {
        const lease = &root.polkit_keys;
        if (lease.owner == seat and seat.server.*.locker == null) return lease;
    }
    return null;
}

fn neutral(seat: *Seat) bool {
    if (seat.keys.size != 0 or seat.depressed != 0 or seat.latched != 0) return false;
    if (seat.buttons != 0 or seat.grab.target != null or seat.grab.peer != null or seat.transfer != null or
        seat.desktop_grab or seat.panel_grab or seat.dismiss_grab or seat.band_buttons or
        seat.switcher_pointer_grab or seat.xdg_menu_opener_grab or seat.protocols.active != null or
        seat.switcher.count != 0 or seat.xdg_menu_target != 0 or c.popup_grab(seat.server) != null or
        seat.scrolling or c.touch_active(&seat.touch)) return false;
    for (seat.gesture_keys) |word| if (word != 0) return false;
    return true;
}

pub fn acquire(self: *Lease, seat: *Seat) u64 {
    if (self.owner != null or !seat.active or seat.server.*.locker != null or !neutral(seat)) return 0;
    // Aggregate seat.buttons can be cleared by reset. A live direct seat
    // still needs an independent neutral-start observation before admission.
    if (seat.server.*.direct_input_owner != null) return 0;
    if (self.serial == ~@as(u64, 0)) return 0;
    self.serial += 1;
    self.uncertain = false;
    self.buttons = 0;
    self.pad_busy = false;
    self.mice = @splat(.{});
    self.owner = seat;
    self.draining = false;
    seat.start_tap = 0;
    focus.hover(seat, null);
    focus.focus(seat, null);
    return if (self.owner == seat) self.serial else 0;
}

pub fn retire(self: *Lease, seat: *Seat, serial: u64) bool {
    if (self.owner != seat or self.serial != serial or self.draining) return false;
    self.draining = true;
    self.checkDrain(seat);
    return true;
}

pub fn checkDrain(self: *Lease, seat: *Seat) void {
    if (self.pointerBusy() or self.uncertain or !self.draining or !neutral(seat)) return;
    self.owner = null;
    focus.sync(seat);
}

// Called only for the pad selected by Input.physical, before the common
// null-pointer callback loses the source. Preserve strict DWT filtering
// exactly once. Its permissive unknown releases are not matched edges.
pub inline fn padButton(seat: *Seat, devices: anytype, pad: *@import("input/strict_dwt.zig").Pointer, code: u32, pressed: bool, blocked: bool) bool {
    const lease = current(seat) orelse return pad.button(code, pressed, blocked);
    const tracked = code >= 0x110 and code <= 0x117;
    const held = tracked and pad.forwarded.isSet(code);
    if (!pad.button(code, pressed, blocked)) return false;
    if (!tracked) {
        lease.uncertain = true;
    } else if (pressed) {
        if (held) lease.uncertain = true;
        lease.pad_busy = true;
    } else if (held and lease.pad_busy) {
        // Never retain map pointers across callbacks or device replacement.
        var entries = devices.valueIterator();
        while (entries.next()) |device| {
            if (device.pad) |*other| if (other.forwarded.count() != 0) return false;
        }
        lease.pad_busy = false;
        lease.checkDrain(seat);
    }
    return false;
}

pub fn pointerBusy(self: *const Lease) bool {
    if (self.pad_busy or self.buttons != 0) return true;
    for (self.mice) |mouse| if (mouse.held != 0) return true;
    return false;
}

// Only the direct libinput branch supplies a registered mouse token.
// Untracked presses or ambiguous repeats require a trusted seat reset.
pub fn mouseButton(self: *Lease, seat: *Seat, registered: ?u64, code: u32, pressed: bool) void {
    if (current(seat) != self) return;
    const token = registered orelse 0;
    if (token == 0 or code < 0x110 or code > 0x117) {
        if (pressed) self.uncertain = true;
        return;
    }
    const bit = @as(u8, 1) << @as(u3, @truncate(code));
    var empty: ?*Mouse = null;
    for (&self.mice) |*mouse| {
        if (mouse.held == 0) empty = mouse;
        if (mouse.token != token) continue;
        if (pressed) {
            if (mouse.held & bit != 0) self.uncertain = true;
            mouse.held |= bit;
        } else if (mouse.held & bit != 0) {
            mouse.held &= ~bit;
            if (mouse.held == 0) mouse.token = 0;
            self.checkDrain(seat);
        }
        return;
    }
    if (!pressed) return;
    const slot = empty orelse {
        self.uncertain = true;
        return;
    };
    slot.* = .{ .token = token, .held = bit };
}

pub inline fn pointerLost(seat: *Seat) void {
    if (current(seat)) |lease| {
        // Removal cleanup may emit a null-source release. Only a seat
        // reset can retire unresolved ownership after losing the roster.
        lease.uncertain = true;
    }
}

// Only match edges on the replay's bound parent pointer stream. This
// pairs events, never authenticates a device. Direct input, emulation and
// injection share the null pointer route and cannot discharge a press.
pub fn button(self: *Lease, seat: *Seat, source: ?*c.struct_wl_pointer, code: u32, state: u32) void {
    if (source == null or source != seat.pointer or code < 0x110 or code > 0x117) {
        if (state != c.WL_POINTER_BUTTON_STATE_RELEASED) self.uncertain = true;
        return;
    }
    const bit = @as(u8, 1) << @as(u3, @truncate(code));
    switch (state) {
        c.WL_POINTER_BUTTON_STATE_PRESSED => {
            if (self.buttons & bit != 0) self.uncertain = true;
            self.buttons |= bit;
        },
        c.WL_POINTER_BUTTON_STATE_RELEASED => self.buttons &= ~bit,
        else => self.uncertain = true,
    }
    self.checkDrain(seat);
}

// Lock reset and seat destruction own the reset.
// Never restore a client's focus from the outgoing session.
pub inline fn reset(seat: *Seat) void {
    const root = @import("root");
    if (comptime @hasDecl(root, "polkit_keys")) {
        if (root.polkit_keys.owner == seat) {
            root.polkit_keys.mice = @splat(.{});
            root.polkit_keys.owner = null;
        }
    }
}
