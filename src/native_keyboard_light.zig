//! The keyboard's light in Clint. The level saved for each power source is set
//! at login, when the source changes and when the saved level changes; what the
//! user sets in between stays. The keyboard's own keys are handled by the
//! firmware, and only shown here.
const std = @import("std");
const cfg = @import("config").power;
const native = @import("c_native");
const ui = @import("ui");
const Host = @import("native_desktop.zig").Host;
const Watch = @import("keyboard_backlight.zig");
const Light = @This();
const a = std.heap.c_allocator;

const Wanted = struct { source: cfg.Source, level: ?u32 };

source: ?cfg.Source = null,
/// What was asked last. Not yet asked while another session is in front.
asked: ?Wanted = null,
/// The last change did not work.
failed: bool = false,
watch: ?*Watch = null,

pub fn start(self: *Light, host: *Host) void {
    self.watch = Watch.create(a, host.loop, host.env, .{ .context = host, .changed = shown }) catch null;
}

pub fn deinit(self: *Light) void {
    if (self.watch) |watch| watch.destroy();
    self.* = .{};
}

/// Called often: a comparison, unless there is something to set.
pub fn update(self: *Light, host: *Host) void {
    const prefs = if (host.preferences) |*prefs| prefs else return;
    if (prefs.power.enabled == false) return;
    const battery = host.battery.state;
    if (!battery.valid) return;
    self.source = if (!battery.present) .plugged_in else if (battery.external_power) |external| (if (external) .plugged_in else .on_battery) else self.source;
    const source = self.source orelse return;
    const wanted: Wanted = .{ .source = source, .level = prefs.power.profile(source).keyboard_brightness };
    if (std.meta.eql(self.asked, @as(?Wanted, wanted))) return;
    const level = wanted.level orelse {
        self.asked = wanted;
        self.failed = false;
        return;
    };
    if (!host.brightnessAllowed()) return;
    self.asked = wanted;
    host.keyboard_brightness.setAuto(host, @as(f32, @floatFromInt(level)) / 100);
}

fn shown(context: *anyopaque, current: u32, maximum: u32) void {
    const host = Host.from(context);
    if (!native.desktop_in_front(host.server)) return;
    host.osd.show(.{ .kind = .keyboard_backlight, .keyboard = .{ .current = current, .maximum = maximum } }, ui.anim.nowMs());
    Host.notificationChanged(host);
}
