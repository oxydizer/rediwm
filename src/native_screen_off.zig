//! Clint switches the displays off when nobody has used the session for as
//! long as the saved settings say, and on again at the first input. Who used
//! it last, and which app keeps it awake, is known in `native_idle.zig`.
//!
//! One timer, set to the moment the displays would go off. Input does not
//! touch it: when it fires, it looks at the last input and may wait again.
//! While an app keeps the session awake there is none.
const std = @import("std");
const wl = @import("wayland").server.wl;
const config = @import("config");
const native = @import("c_native");
const Host = @import("native_desktop.zig").Host;
const ScreenOff = @This();
const ms = std.time.ns_per_ms;
const log = std.log.scoped(.idle);

timer: ?*wl.EventSource = null,

pub fn start(self: *ScreenOff, host: *Host) void {
    // The displays are ours only on a seat of our own.
    if (!host.managed_seat) return;
    self.timer = host.loop.addTimer(*Host, due, host) catch |err| return log.warn("displays stay on when idle: {t}", .{err});
    self.update(host);
}

pub fn deinit(self: *ScreenOff) void {
    if (self.timer) |timer| timer.remove();
    self.* = .{};
}

/// The settings, the power source, the session or who keeps it awake changed.
pub fn update(self: *ScreenOff, host: *Host) void {
    const timer = self.timer orelse return;
    var held = false;
    const idle_ns = native.desktop_idle_ns(host.server, &held);
    const limit = if (host.preferences) |*prefs| limitMs(prefs, host.battery.state) else 0;
    const wait = delay(limit, held, idle_ns);
    if (native.desktop_displays_dark(host.server)) {
        // Off, or about to. A longer time counts only while they are still on.
        if (wait == null or (wait.? > 0 and native.desktop_displays_darkening(host.server)))
            native.desktop_set_displays_dark(host.server, false);
        return;
    }
    if (wait == 0 or wait == null) {
        timer.timerUpdate(0) catch {};
        if (wait != null) {
            log.info("displays off after {d} s without input", .{idle_ns / std.time.ns_per_s});
            native.desktop_set_displays_dark(host.server, true);
        }
    } else timer.timerUpdate(wait.?) catch {};
}

fn due(host: *Host) c_int {
    host.screen_off.update(host);
    return 0;
}

/// In milliseconds; zero means never.
fn limitMs(prefs: *const config.loader.Config, battery: @import("taskbar/battery.zig").State) u64 {
    var idle = prefs.idle;
    if (prefs.power.enabled != false) {
        const on_battery = battery.valid and battery.present and battery.external_power == false;
        idle = config.power.idle(prefs.power.profile(if (on_battery) .on_battery else .plugged_in), idle);
    }
    if ((prefs.power.enabled orelse idle.enabled orelse true) == false) return 0;
    return @as(u64, idle.blank_after_seconds) * std.time.ms_per_s;
}

/// Milliseconds to wait, zero for now, null for nothing to wait for.
fn delay(limit_ms: u64, held: bool, idle_ns: u64) ?c_int {
    if (limit_ms == 0 or held) return null;
    const left = limit_ms *| ms -| idle_ns;
    return @intCast(@min(left / ms + @intFromBool(left % ms != 0), std.math.maxInt(c_int)));
}

test "native screen off waits for the rest of the time, and only when it may" {
    const t = std.testing;
    try t.expectEqual(@as(?c_int, null), delay(0, false, 5 * ms));
    try t.expectEqual(@as(?c_int, null), delay(1000, true, 5000 * ms));
    try t.expectEqual(@as(?c_int, 400), delay(1000, false, 600 * ms));
    try t.expectEqual(@as(?c_int, 1), delay(1000, false, 1000 * ms - 1));
    try t.expectEqual(@as(?c_int, 0), delay(1000, false, 1000 * ms));
    try t.expectEqual(@as(?c_int, std.math.maxInt(c_int)), delay(std.math.maxInt(u64), false, 0));

    var prefs: config.loader.Config = undefined;
    prefs.idle = .{ .blank_after_seconds = 600 };
    prefs.power = .{ .on_battery = .{ .blank_after_seconds = 60 } };
    const battery = @import("taskbar/battery.zig").State{ .valid = true, .present = true, .external_power = false };
    try t.expectEqual(@as(u64, 60_000), limitMs(&prefs, battery));
    // No battery, or not known yet: as with the charger in.
    try t.expectEqual(@as(u64, 600_000), limitMs(&prefs, .{}));
    prefs.idle.enabled = false;
    try t.expectEqual(@as(u64, 0), limitMs(&prefs, battery));
    prefs.power.enabled = true;
    try t.expectEqual(@as(u64, 60_000), limitMs(&prefs, battery));
    prefs.power.enabled = false;
    prefs.idle.enabled = true;
    try t.expectEqual(@as(u64, 0), limitMs(&prefs, battery));
}
