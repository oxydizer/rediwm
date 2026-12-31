//! Keyboard exclusion only. The linked seat replay owns the only instance.
//! No event here authorizes input or supplies text to a conversation.
const Seat = @import("native_scene").struct_seat;
const Lease = @This();
const focus = @import("native_seat_focus.zig");

owner: ?*Seat = null,
serial: u64 = 0,
draining: bool = false,
uncertain: bool = false,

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
    for (seat.gesture_keys) |word| if (word != 0) return false;
    return true;
}

pub fn acquire(self: *Lease, seat: *Seat) u64 {
    if (self.owner != null or !seat.active or seat.server.*.locker != null or !neutral(seat)) return 0;
    if (self.serial == ~@as(u64, 0)) return 0;
    self.serial += 1;
    self.uncertain = false;
    self.owner = seat;
    self.draining = false;
    seat.start_tap = 0;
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
    if (self.uncertain or !self.draining or !neutral(seat)) return;
    self.owner = null;
    focus.sync(seat);
}

// Existing keyboard leave, lock reset and seat destruction own the reset.
// Never restore a client's focus from the outgoing session.
pub inline fn reset(seat: *Seat) void {
    const root = @import("root");
    if (comptime @hasDecl(root, "polkit_keys")) {
        if (root.polkit_keys.owner == seat) root.polkit_keys.owner = null;
    }
}
