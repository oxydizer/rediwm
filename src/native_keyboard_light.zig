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

/// From the saved file: a preview changes no hardware.
power: cfg.Config = .{},
source: ?cfg.Source = null,
/// Asked, and not finished yet.
sent: ?Wanted = null,
/// Finished, well or not. Asked again only when something changes.
done: ?Wanted = null,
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

/// Called often: a comparison, unless there is something to set. A level that
/// could not be set because another session came to the front is asked again
/// when this one is back.
pub fn update(self: *Light, host: *Host) void {
    if (self.power.enabled == false) return self.withdraw(host, null);
    const battery = host.battery.state;
    if (!battery.valid) return;
    self.source = if (!battery.present) .plugged_in else if (battery.external_power) |external| (if (external) .plugged_in else .on_battery) else self.source;
    const source = self.source orelse return;
    const wanted: Wanted = .{ .source = source, .level = self.power.profile(source).keyboard_brightness };
    const level = wanted.level orelse return self.withdraw(host, wanted);
    if (self.sent) |sent| {
        if (std.meta.eql(sent, wanted)) {
            if (host.keyboard_brightness.busy()) return;
        } else {
            // Out of date from now on, also if the new one has to wait.
            host.keyboard_brightness.cancelAuto();
            self.sent = null;
            // The device may have taken it, so the last answer proves nothing.
            self.done = null;
        }
    } else if (std.meta.eql(self.done, @as(?Wanted, wanted))) return;
    if (!host.brightnessAllowed()) return;
    self.sent = wanted;
    host.keyboard_brightness.setAuto(host, @as(f32, @floatFromInt(level)) / 100);
}

/// Nothing is wanted any more.
fn withdraw(self: *Light, host: *Host, done: ?Wanted) void {
    if (self.sent != null) host.keyboard_brightness.cancelAuto();
    self.sent = null;
    self.done = done;
    self.failed = false;
}

/// The device answered, or was not asked after all.
pub fn finished(self: *Light, host: *Host, level: ?f32) void {
    const sent = self.sent orelse return;
    // A newer one is on its way.
    if (host.keyboard_brightness.busy()) return;
    self.sent = null;
    if (host.keyboard_brightness.interrupted) return;
    self.done = sent;
    self.failed = level == null;
}

fn shown(context: *anyopaque, current: u32, maximum: u32) void {
    const host = Host.from(context);
    if (!native.desktop_in_front(host.server)) return;
    host.osd.show(.{ .kind = .keyboard_backlight, .keyboard = .{ .current = current, .maximum = maximum } }, ui.anim.nowMs());
    Host.notificationChanged(host);
}
