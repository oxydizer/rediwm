//! Keyboard and aggregate pointer exclusion. The linked seat replay owns the only instance.
//! No event here authorizes input or supplies text to a conversation.
const c = @import("native_scene");
const Seat = c.struct_seat;
const Lease = @This();
const focus = @import("native_seat_focus.zig");

owner: ?*Seat = null,
serial: u64 = 0,
draining: bool = false,
uncertain: bool = false,
buttons: u8 = 0,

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
    if (self.serial == ~@as(u64, 0)) return 0;
    self.serial += 1;
    self.uncertain = false;
    self.buttons = 0;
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
    if (self.buttons != 0 or self.uncertain or !self.draining or !neutral(seat)) return;
    self.owner = null;
    focus.sync(seat);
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
        if (root.polkit_keys.owner == seat) root.polkit_keys.owner = null;
    }
}
