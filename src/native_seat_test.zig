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
