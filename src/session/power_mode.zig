//! When the power mode changes by itself, for both sessions: with the power
//! source, and to Power Saver below a battery level. Only decides; the request
//! waits here until the power profile service can take it.
const std = @import("std");
const cfg = @import("config").power;
const battery = @import("../taskbar/battery.zig");
const profiles = @import("../power_profiles.zig");
const Profile = profiles.Profile;
const Self = @This();

pending: ?Profile = null,
saver_active: bool = false,
/// The mode from before Power Saver.
saver_restore: ?Profile = null,

/// What the service has now.
pub const Now = struct {
    active: ?Profile = null,
    pending_sets: usize = 0,

    pub fn of(manager: ?*const profiles.Manager) Now {
        return if (manager) |value| .{ .active = value.active, .pending_sets = value.pending_sets } else .{};
    }
};

fn profile(value: cfg.Mode) ?Profile {
    return switch (value) {
        .unchanged => null,
        .power_saver => .power_saver,
        .balanced => .balanced,
        .performance => .performance,
    };
}

/// The power source changed, or the mode that is saved for it.
pub fn follow(self: *Self, wanted: cfg.Mode, now: Now) void {
    const restore = if (now.active == .power_saver) self.saver_restore else null;
    self.saver_active = false;
    self.saver_restore = null;
    self.pending = profile(wanted) orelse restore;
}

/// `wanted`: the mode saved for the present power source.
pub fn level(self: *Self, state: battery.State, saver_percent: u32, wanted: cfg.Mode, now: Now) void {
    const percent = state.percent orelse return;
    // Some firmware says "Discharging" with the charger in.
    const draining = state.discharging and !state.charging and state.external_power != true;
    const low = draining and saver_percent > 0 and percent <= saver_percent;
    const recovered = !draining or saver_percent == 0 or percent > @min(100, saver_percent + 5);
    if (low and !self.saver_active) {
        self.saver_active = true;
        self.saver_restore = profile(wanted) orelse now.active;
        self.pending = .power_saver;
    } else if (recovered and self.saver_active) {
        self.saver_active = false;
        if (self.pending == .power_saver) {
            // Recovery can precede service startup: cancel the stale request.
            self.pending = self.saver_restore;
        } else if (self.saver_restore) |restore| {
            if (now.active == .power_saver or now.pending_sets > 0) self.pending = profile(wanted) orelse restore;
        }
        self.saver_restore = null;
    }
}

/// The user chose a mode: it lasts until the next change of the source.
pub fn manual(self: *Self) void {
    self.pending = null;
    self.saver_restore = null;
}

pub fn confirmed(self: *Self, now: Profile) void {
    if (now != .power_saver) self.saver_restore = null;
}

/// Hands the waiting request to the service, once it is there.
pub fn send(self: *Self, manager: ?*profiles.Manager) error{Unsupported}!void {
    const wanted = self.pending orelse return;
    const service = manager orelse return;
    if (!service.isAvailable()) return;
    self.pending = null;
    if (!service.supports(wanted)) return error.Unsupported;
    self.replacing(service.active);
    service.selectAuto(wanted);
}

/// The service may have come after the battery was low already.
fn replacing(self: *Self, active: ?Profile) void {
    if (self.saver_active and self.saver_restore == null) self.saver_restore = active;
}

test "native power mode follows the source, and Power Saver gives back what it replaced" {
    const t = std.testing;
    const draining = struct {
        fn at(percent: u8) battery.State {
            return .{ .valid = true, .present = true, .discharging = true, .percent = percent };
        }
    }.at;
    var mode: Self = .{};
    mode.follow(.performance, .{ .active = .balanced });
    try t.expectEqual(@as(?Profile, .performance), mode.pending);
    mode.follow(.unchanged, .{ .active = .performance });
    try t.expectEqual(@as(?Profile, null), mode.pending);
    // Low battery, once; five percent more before it is over.
    mode.level(draining(15), 15, .unchanged, .{ .active = .balanced });
    try t.expect(mode.pending == .power_saver and mode.saver_restore == .balanced);
    mode.pending = null;
    mode.level(draining(14), 15, .unchanged, .{ .active = .power_saver });
    mode.level(draining(20), 15, .unchanged, .{ .active = .power_saver });
    try t.expect(mode.pending == null and mode.saver_active);
    mode.level(draining(21), 15, .unchanged, .{ .active = .power_saver });
    try t.expect(mode.pending == .balanced and !mode.saver_active);
    // The charger goes in while Power Saver is on, and nothing is saved for it.
    mode = .{};
    mode.level(draining(10), 15, .unchanged, .{ .active = .performance });
    mode.pending = null;
    mode.follow(.unchanged, .{ .active = .power_saver });
    try t.expectEqual(@as(?Profile, .performance), mode.pending);
    // Low with the charger in, whatever the firmware calls it.
    mode = .{};
    var plugged = draining(10);
    plugged.external_power = true;
    mode.level(plugged, 15, .performance, .{ .active = .performance });
    try t.expect(mode.pending == null and !mode.saver_active);
    mode.level(draining(10), 15, .unchanged, .{ .active = .balanced });
    mode.pending = null;
    mode.level(plugged, 15, .unchanged, .{ .active = .power_saver });
    try t.expect(mode.pending == .balanced and !mode.saver_active);
    // Low before the service was there.
    mode = .{};
    mode.level(draining(10), 15, .unchanged, .{});
    try t.expect(mode.pending == .power_saver and mode.saver_restore == null);
    mode.pending = null;
    mode.replacing(.balanced);
    mode.level(draining(40), 15, .unchanged, .{ .active = .power_saver });
    try t.expectEqual(@as(?Profile, .balanced), mode.pending);
    // The user's choice stays.
    mode = .{};
    mode.level(draining(10), 15, .balanced, .{ .active = .balanced });
    mode.manual();
    mode.level(draining(40), 15, .balanced, .{ .active = .performance });
    try t.expectEqual(@as(?Profile, null), mode.pending);
}
