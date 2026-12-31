//! Linked seat replay has no scene or theme. Supply only a bottom rim hit
//! and its minimize collaborator. The actual scene is tested in transactions.
const c = @import("native_scene");
comptime {
    _ = @import("native_seat.zig");
}

pub const seat_band_fixture = struct {
    const Surface = c.struct_surface;
    extern fn bottom_control() ?*Surface;
    extern fn rim_resize_edges() u32;
    extern fn rim_outer_reach() bool;
    const Slot = enum { bottom };
    pub const Hit = struct { surface: *Surface, slot: Slot = .bottom, resize_edges: u32 = 0, outer_reach: bool = false, title: ?@import("native_band.zig").Part = null, seam: bool = false };
    var owner: ?*Surface = null;

    pub fn hit(_: *c.struct_server, _: f64, _: f64) ?Hit {
        return .{ .surface = bottom_control() orelse return null, .resize_edges = rim_resize_edges(), .outer_reach = rim_outer_reach() };
    }
    pub fn mark(s: *Surface, slot: ?Slot) void {
        owner = if (slot != null) s else null;
    }
    pub fn rimMoves(s: *const Surface) bool {
        return s.tile == 0 and s.automatic_box.width == 0;
    }
    pub fn release(s: *Surface, _: f64, _: f64, click: bool) void {
        defer owner = null;
        if (click and owner == s and bottom_control() == s) c.window_minimize(s);
    }
};

// Drive the real host curve without a wall clock in linked input replay.
const motion = @import("ui").anim;
var scroll: motion.Anim = .{};
var instant: i64 = 0;
export fn switcher_time(ms: i64, reduced: bool) void {
    instant = ms;
    motion.setReducedMotion(reduced);
}
export fn switcher_sample(_: ?*anyopaque, selected: u32, opening: bool, moving: [*c]bool) i32 {
    return @import("switcher/slide.zig").sample(&scroll, instant, selected, opening, moving orelse unreachable);
}

pub var polkit_keys: @import("native_polkit_keys.zig") = .{};
export fn replay_polkit_acquire(seat: *c.struct_seat) u64 {
    return polkit_keys.acquire(seat);
}
export fn replay_polkit_retire(seat: *c.struct_seat, serial: u64) bool {
    return polkit_keys.retire(seat, serial);
}
export fn replay_polkit_focus(seat: *c.struct_seat, surface: *c.struct_surface) void {
    @import("native_seat_focus.zig").focus(seat, surface);
}

// Stand-ins for already registered pads. This exercises the actual filter
// and lease handoff, not libinput discovery or hardware provenance.
export fn replay_polkit_pad_edges(seat: *c.struct_seat) bool {
    const std = @import("std");
    const Keys = @import("native_polkit_keys.zig");
    const Entry = struct { pad: ?@import("input/strict_dwt.zig").Pointer = .{} };
    const alloc = std.heap.c_allocator;
    var devices: std.AutoHashMapUnmanaged(u8, Entry) = .empty;
    defer devices.deinit(alloc);
    devices.put(alloc, 1, .{}) catch return false;
    devices.put(alloc, 2, .{}) catch return false;
    const first = &devices.getPtr(1).?.pad.?;
    const second = &devices.getPtr(2).?.pad.?;
    const serial = polkit_keys.acquire(seat);
    if (serial == 0 or Keys.padButton(seat, &devices, first, 272, true, false)) return false;
    if (!polkit_keys.retire(seat, serial)) return false;
    c.seat_button(seat, null, 0, 10, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (Keys.padButton(seat, &devices, second, 272, false, false) or
        Keys.padButton(seat, &devices, first, 273, false, false) or Keys.current(seat) == null) return false;
    if (Keys.padButton(seat, &devices, second, 272, true, false) or
        Keys.padButton(seat, &devices, first, 272, false, false) or Keys.current(seat) == null) return false;
    if (Keys.padButton(seat, &devices, second, 272, false, false) or Keys.current(seat) != null) return false;

    const next = polkit_keys.acquire(seat);
    if (next == 0 or Keys.padButton(seat, &devices, first, 272, true, false)) return false;
    if (!devices.remove(1)) return false;
    Keys.pointerLost(seat);
    if (!polkit_keys.retire(seat, next)) return false;
    c.seat_button(seat, null, 0, 11, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (Keys.current(seat) == null) return false;
    seat.server.*.reset_input.?(seat);
    if (Keys.current(seat) != null or polkit_keys.retire(seat, next)) return false;

    // Registration tokens stand in for two live mice, never libinput
    // devices. A null-source release cannot complete a registered pair.
    seat.buttons = 1;
    const refused = polkit_keys.acquire(seat) == 0;
    seat.buttons = 0;
    if (!refused) return false;
    const mouse = polkit_keys.acquire(seat);
    if (mouse == 0) return false;
    polkit_keys.mouseButton(seat, 11, 272, true);
    polkit_keys.mouseButton(seat, 12, 272, true);
    if (!polkit_keys.retire(seat, mouse)) return false;
    c.seat_button(seat, null, 0, 12, 272, c.WL_POINTER_BUTTON_STATE_RELEASED);
    polkit_keys.mouseButton(seat, null, 272, false);
    polkit_keys.mouseButton(seat, 13, 272, false);
    polkit_keys.mouseButton(seat, 11, 273, false);
    polkit_keys.mouseButton(seat, 12, 272, false);
    if (Keys.current(seat) == null) return false;
    polkit_keys.mouseButton(seat, 11, 272, false);
    if (Keys.current(seat) != null) return false;

    const lost = polkit_keys.acquire(seat);
    if (lost == 0) return false;
    polkit_keys.mouseButton(seat, 11, 272, true);
    Keys.pointerLost(seat);
    if (!polkit_keys.retire(seat, lost)) return false;
    polkit_keys.mouseButton(seat, 14, 272, false);
    polkit_keys.mouseButton(seat, 11, 272, false);
    if (Keys.current(seat) == null) return false;
    seat.server.*.reset_input.?(seat);
    if (Keys.current(seat) != null or polkit_keys.retire(seat, lost)) return false;

    const full = polkit_keys.acquire(seat);
    if (full == 0) return false;
    for (1..10) |token| polkit_keys.mouseButton(seat, @as(u64, token), 272, true);
    if (!polkit_keys.retire(seat, full)) return false;
    for (1..10) |token| polkit_keys.mouseButton(seat, @as(u64, token), 272, false);
    if (Keys.current(seat) == null) return false;
    seat.server.*.reset_input.?(seat);
    return Keys.current(seat) == null;
}
