//! Classic registration metadata only. No key events, retained libinput
//! handles, callbacks, lease publication or changes to ordinary seat state.
const std = @import("std");
const physical = @import("strict_dwt.zig").physical;
const Registration = @import("../capture/prompt_lease.zig").Registration;
const Roster = @This();

const Entry = struct { device: *const anyopaque, generation: u64 };
seat: ?*const anyopaque = null,
name: [256]u8 = @splat(0),
epoch: u64 = 0,
last_generation: u64 = 0,
terminal: bool = false,
// Bound metadata independently of normal keyboard enrollment. Overflow
// disables eligibility for the entire seat, never drops a normal device.
entries: [32]Entry = undefined,
count: usize = 0,

fn advance(self: *Roster) bool {
    if (self.terminal) return false;
    self.epoch = std.math.add(u64, self.epoch, 1) catch {
        self.terminal = true;
        self.seat = null;
        self.count = 0;
        return false;
    };
    return true;
}

pub fn leave(self: *Roster, terminal: bool) void {
    self.seat = null;
    self.count = 0;
    self.name = @splat(0);
    _ = self.advance();
    if (terminal) self.terminal = true;
}

pub fn enter(self: *Roster, seat: *const anyopaque, name: []const u8) void {
    self.leave(false);
    if (self.terminal or name.len == 0 or name.len >= self.name.len or
        std.mem.indexOfScalar(u8, name, 0) != null) return;
    self.seat = seat;
    @memcpy(self.name[0..name.len], name);
}

pub fn remove(self: *Roster, device: *const anyopaque) void {
    if (!self.advance()) return;
    for (self.entries[0..self.count], 0..) |entry, i| {
        if (entry.device != device) continue;
        self.count -= 1;
        self.entries[i] = self.entries[self.count];
        return;
    }
}

// The caller obtains the handle only through wlroots' checked libinput
// accessor, at keyboard registration or after reacquiring the native seat.
pub fn add(self: *Roster, comptime C: type, seat: *const anyopaque, device: *const anyopaque, handle: anytype) void {
    self.remove(device); // Replacement also retires a prior identity on refusal.
    if (self.terminal or self.seat != seat) return;
    const native = handle orelse return;
    if (C.libinput_device_has_capability(native, C.LIBINPUT_DEVICE_CAP_KEYBOARD) == 0 or
        !physical(C, native, "ID_INPUT_KEYBOARD")) return;
    const physical_seat = C.libinput_device_get_seat(native) orelse return;
    const name = C.libinput_seat_get_physical_name(physical_seat) orelse return;
    if (!std.mem.eql(u8, std.mem.span(name), std.mem.sliceTo(&self.name, 0))) return;
    if (self.count == self.entries.len) return self.leave(true);
    self.last_generation = std.math.add(u64, self.last_generation, 1) catch return self.leave(true);
    self.entries[self.count] = .{ .device = device, .generation = self.last_generation };
    self.count += 1;
}

pub fn lookup(self: *const Roster, device: *const anyopaque) ?Registration {
    const seat = self.seat orelse return null;
    for (self.entries[0..self.count]) |entry| {
        if (entry.device == device) return .{
            .device = device,
            .generation = entry.generation,
            .seat = seat,
            .seat_epoch = self.epoch,
        };
    }
    return null;
}

pub fn current(self: *const Roster, registration: Registration, login_seat: []const u8) bool {
    const found = self.lookup(registration.device) orelse return false;
    return found.seat == registration.seat and found.seat_epoch == registration.seat_epoch and
        found.generation == registration.generation and std.mem.eql(u8, login_seat, std.mem.sliceTo(&self.name, 0));
}
