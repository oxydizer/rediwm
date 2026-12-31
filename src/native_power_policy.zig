//! What Clint sets by itself for each power source: screen brightness, the
//! keyboard's light and the power mode. Each is set at login, when the source
//! changes and when the saved value changes; what the user sets in between
//! stays. Idle deadlines live in `native_screen_off.zig`.
//!
//! The keyboard's own keys are handled by the firmware, and only shown here.
const std = @import("std");
const cfg = @import("config").power;
const i18n = @import("i18n");
const native = @import("c_native");
const ui = @import("ui");
const Host = @import("native_desktop.zig").Host;
const Watch = @import("keyboard_backlight.zig");
const PowerMode = @import("session/power_mode.zig");
const Policy = @This();
const a = std.heap.c_allocator;

/// From the saved file: a preview changes no hardware.
power: cfg.Config = .{},
source: ?cfg.Source = null,
screen: Level = .{},
keyboard: Level = .{},
mode: PowerMode = .{},
mode_for: ?struct { source: cfg.Source, mode: cfg.Mode } = null,
/// Why the last automatic change of the mode did not work.
mode_failure: ?[]const u8 = null,
watch: ?*Watch = null,

pub fn start(self: *Policy, host: *Host) void {
    self.watch = Watch.create(a, host.loop, host.env, .{ .context = host, .changed = shown }) catch null;
}

pub fn deinit(self: *Policy) void {
    if (self.watch) |watch| watch.destroy();
    self.* = .{};
}

/// Called often: comparisons, unless there is something to set. What another
/// session in front made impossible is done when this one is back.
pub fn update(self: *Policy, host: *Host) void {
    // Without a known battery too: what is on its way must not be written.
    if (self.power.enabled == false) {
        if (host.power_profiles) |service| service.forgetAuto();
        self.screen.withdraw(&host.brightness, null);
        self.keyboard.withdraw(&host.keyboard_brightness, null);
        self.mode = .{};
        self.mode_for = null;
        self.mode_failure = null;
        return;
    }
    const battery = host.battery.state;
    if (!battery.valid) return;
    self.source = if (!battery.present) .plugged_in else if (battery.external_power) |external| (if (external) .plugged_in else .on_battery) else self.source;
    const source = self.source orelse return;
    const saved = self.power.profile(source);
    const allowed = host.brightnessAllowed();
    self.screen.update(host, &host.brightness, source, if (saved.brightness != 0) saved.brightness else null, allowed);
    self.keyboard.update(host, &host.keyboard_brightness, source, saved.keyboard_brightness, allowed);
    if (!allowed) return;
    const now: PowerMode.Now = .of(host.power_profiles);
    if (self.mode_for == null or self.mode_for.?.source != source or self.mode_for.?.mode != saved.mode) {
        self.mode_for = .{ .source = source, .mode = saved.mode };
        if (host.power_profiles) |service| service.forgetAuto();
        self.mode_failure = null;
        self.mode.follow(saved.mode, now);
    }
    self.mode.level(battery, self.power.power_saver_percent, saved.mode, now);
    self.mode.send(host.power_profiles) catch {
        self.mode_failure = i18n.tr("The configured power mode is unavailable.");
    };
}

/// The service refused, or did not answer.
pub fn modeFailed(self: *Policy, reason: []const u8) void {
    self.mode_failure = reason;
}

/// The mode is another one now, whoever changed it.
pub fn modeConfirmed(self: *Policy, now: @import("power_profiles.zig").Profile) void {
    self.mode_failure = null;
    self.mode.confirmed(now);
}

/// For the Power page.
pub fn message(self: *const Policy) ?[]const u8 {
    if (self.screen.failed or self.keyboard.failed) return i18n.tr("Brightness could not be changed. Check backlight support and permissions.");
    return self.mode_failure;
}

/// One backlight.
pub const Level = struct {
    const Wanted = struct { source: cfg.Source, percent: ?u32 };

    /// Asked, and not finished yet.
    sent: ?Wanted = null,
    /// Finished, well or not. Asked again only when something changes.
    done: ?Wanted = null,
    /// The last change did not work.
    failed: bool = false,

    fn update(self: *Level, host: *Host, device: anytype, source: cfg.Source, percent: ?u32, allowed: bool) void {
        const wanted: Wanted = .{ .source = source, .percent = percent };
        const value = percent orelse return self.withdraw(device, wanted);
        if (self.sent) |sent| {
            if (std.meta.eql(sent, wanted)) {
                if (device.busy()) return;
            } else {
                // Out of date from now on, also if the new one has to wait.
                device.cancelAuto();
                self.sent = null;
                // The device may have taken it, so the last answer proves nothing.
                self.done = null;
            }
        } else if (std.meta.eql(self.done, @as(?Wanted, wanted))) return;
        if (!allowed) return;
        self.sent = wanted;
        device.setAuto(host, @as(f32, @floatFromInt(value)) / 100);
    }

    /// Nothing is wanted any more.
    fn withdraw(self: *Level, device: anytype, done: ?Wanted) void {
        if (self.sent != null) device.cancelAuto();
        self.* = .{ .done = done };
    }

    /// The device answered an automatic level, or was not asked after all.
    pub fn finished(self: *Level, device: anytype, level: ?f32) void {
        const sent = self.sent orelse return;
        // A newer one is on its way.
        if (device.busy()) return;
        self.sent = null;
        if (device.interrupted) return;
        self.done = sent;
        self.failed = level == null;
    }

    /// The user set one, which counts until the next change of the source.
    pub fn manual(self: *Level) void {
        if (self.sent) |sent| self.done = sent;
        self.sent = null;
        self.failed = false;
    }
};

fn shown(context: *anyopaque, current: u32, maximum: u32) void {
    const host = Host.from(context);
    if (!native.desktop_in_front(host.server)) return;
    host.osd.show(.{ .kind = .keyboard_backlight, .keyboard = .{ .current = current, .maximum = maximum } }, ui.anim.nowMs());
    Host.notificationChanged(host);
}
