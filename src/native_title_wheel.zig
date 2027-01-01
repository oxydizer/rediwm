//! The wheel on a titlebar maximizes, restores or minimizes its window, where
//! `titlebar_scroll_window_actions` is on. Classic's rule for a run of steps.
const c = @import("native_scene");
const root = @import("root");
const input = @import("native_seat_input.zig");
const Seat = c.struct_seat;

var wheel: @import("input/titlebar_wheel.zig") = .{};

fn enabled(host: *const c.struct_desktop_host) bool {
    const prefs = if (root.Host.from(host.context orelse return false).preferences) |*value| value else return false;
    return prefs.input.titlebar_scroll_window_actions;
}

/// `direction` is the wheel's own, positive down. True when the turn was the
/// titlebar's, also where it changed nothing.
pub fn turn(seat: *Seat, time_ms: u32, direction: f64) bool {
    if (direction == 0) return false;
    const host: *const c.struct_desktop_host = seat.server.*.desktop_input orelse return false;
    if (!enabled(host)) return false;
    // Alt, Ctrl and Super with the wheel are other commands, unless a client
    // took the shell's shortcuts.
    if (seat.shortcuts_active == null) {
        if (host.switcher_modifiers) |held| if (held(host.context) != 0) return false;
        if (host.move_modifier) |held| if (held(host.context)) return false;
    }
    const target = input.bandTarget(seat) orelse return false;
    if (target.outer_reach or target.title == null or target.title.? != .title) return false;
    const surface = target.surface;
    if (c.window_modal(surface) != surface) return false;
    seat.start_tap = 0;
    c.idle_activity(seat);
    switch (wheel.action(time_ms, direction, surface.maximized)) {
        .maximize, .restore => _ = c.window_toggle_mode(surface, false),
        .minimize => c.window_minimize(surface),
        .none => {},
    }
    return true;
}
