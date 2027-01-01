//! When a desktop event deserves a sound: pure edge detection and rate
//! limits, shared by both compositors. Every input is a signal the host
//! already has; nothing here asks for a wakeup.
const std = @import("std");
const Event = @import("sound_catalog.zig").Event;

/// Native panel visibility marks both fullscreen and the lock cover quiet.
/// Snapshot only the game policy before the cover; the cover itself is not
/// a reason to suppress the eventual unlock sound. The real user DND remains
/// live, and a game that was quiet before lock stays quiet through release.
pub const LockQuiet = struct {
    game_before_lock: ?bool = null,

    pub fn changed(self: *LockQuiet, locked: bool, dnd: bool, game_dnd: bool) bool {
        if (locked) {
            if (self.game_before_lock == null) self.game_before_lock = game_dnd;
            return dnd or self.game_before_lock.?;
        }
        const game = self.game_before_lock orelse game_dnd;
        self.game_before_lock = null;
        return dnd or game;
    }
};

/// At most one sound per `interval_ms`.
pub const Limiter = struct {
    interval_ms: i64,
    last_ms: ?i64 = null,

    pub fn pass(self: *Limiter, now_ms: i64) bool {
        if (self.last_ms) |last| if (now_ms - last < self.interval_ms) return false;
        self.last_ms = now_ms;
        return true;
    }
};

/// Mains connected or removed. The first reading only sets the baseline.
pub const Power = struct {
    external: ?bool = null,

    /// `warned`: the low battery warning appeared with this reading, which
    /// says more than "unplugged" does.
    pub fn update(self: *Power, present: bool, external: ?bool, warned: bool) ?Event {
        const before = self.external;
        // Unknown for a moment, for example while a dock renegotiates.
        if (external) |known| self.external = known;
        if (warned) return .@"battery-low";
        if (!present or before == null or external == null or before.? == external.?) return null;
        return if (external.?) .@"power-plug" else .@"power-unplug";
    }
};

/// The user asked for another output volume, and the sound server confirmed
/// it. The two arrive in either order: Settings is another process.
pub const Volume = struct {
    const Level = struct { volume: f32, muted: bool };
    /// Between the request and its confirmation.
    const window_ms = 1000;

    level: ?Level = null,
    asked_ms: ?i64 = null,
    changed_ms: ?i64 = null,
    limiter: Limiter = .{ .interval_ms = 150 },

    pub fn asked(self: *Volume, now_ms: i64) ?Event {
        self.asked_ms = now_ms;
        return self.settle(now_ms);
    }

    /// The default output as the server reports it; null without one.
    pub fn confirmed(self: *Volume, volume: ?f32, muted: bool, now_ms: i64) ?Event {
        const before = self.level;
        self.level = if (volume) |value| .{ .volume = value, .muted = muted } else null;
        const old = before orelse return null;
        const new = self.level orelse return null;
        if (old.volume == new.volume and old.muted == new.muted) return null;
        self.changed_ms = now_ms;
        return self.settle(now_ms);
    }

    fn settle(self: *Volume, now_ms: i64) ?Event {
        const request = self.asked_ms orelse return null;
        const change = self.changed_ms orelse return null;
        if (now_ms - request > window_ms or now_ms - change > window_ms) return null;
        // One change is heard once; a held key or a drag asks again.
        self.changed_ms = null;
        const level = self.level orelse return null;
        if (level.muted or level.volume <= 0 or !self.limiter.pass(now_ms)) return null;
        return .@"audio-volume-change";
    }
};

/// Hardware plugged in or out. A device with several interfaces, or a hub,
/// arrives as a burst and is heard once.
pub const Devices = struct {
    /// Back from another console, the kernel devices are opened again.
    const settle_ms = 2000;

    quiet_until_ms: i64 = 0,
    added: Limiter = .{ .interval_ms = 1000 },
    removed: Limiter = .{ .interval_ms = 1000 },

    pub fn resumed(self: *Devices, now_ms: i64) void {
        self.quiet_until_ms = now_ms + settle_ms;
    }

    pub fn changed(self: *Devices, plugged: bool, now_ms: i64) ?Event {
        if (now_ms < self.quiet_until_ms) return null;
        if (!(if (plugged) &self.added else &self.removed).pass(now_ms)) return null;
        return if (plugged) .@"device-added" else .@"device-removed";
    }
};

/// What a notification says about its sound. Borrowed from its message.
pub const Notice = struct {
    sound_name: []const u8 = "",
    category: []const u8 = "",
    /// After the user's rules.
    urgency: u8 = 1,
    suppress: bool = false,

    /// A sender may name an event meant for messages, and no other event and
    /// never a file. Names we do not know fall back as in a sound theme.
    pub fn event(self: Notice) ?Event {
        if (self.suppress) return null;
        var name = self.sound_name;
        while (name.len > 0) {
            if (Event.parse(name)) |known| if (allowed(known)) return known;
            name = name[0 .. std.mem.lastIndexOfScalar(u8, name, '-') orelse break];
        }
        if (self.urgency >= 2) return .@"dialog-warning";
        if (inCategory(self.category, "email")) return .@"message-new-email";
        if (inCategory(self.category, "im")) return .@"message-new-instant";
        if (std.mem.eql(u8, self.category, "transfer.complete")) return .complete;
        if (std.mem.endsWith(u8, self.category, ".error")) return .@"dialog-error";
        return .@"dialog-information";
    }

    fn inCategory(category: []const u8, class: []const u8) bool {
        return std.mem.startsWith(u8, category, class) and (category.len == class.len or category[class.len] == '.');
    }

    fn allowed(candidate: Event) bool {
        return switch (candidate) {
            .bell, .@"dialog-information", .@"dialog-warning", .@"dialog-error", .message, .@"message-new-instant", .@"message-new-email", .complete, .@"battery-low", .@"battery-caution", .@"window-attention" => true,
            else => false,
        };
    }
};

test "sound policy: power edges, first reading, unknown state and the low battery warning" {
    const t = std.testing;
    var power: Power = .{};
    try t.expectEqual(null, power.update(true, true, false));
    try t.expectEqual(null, power.update(true, true, false));
    try t.expectEqual(null, power.update(true, null, false));
    try t.expectEqual(null, power.update(true, true, false));
    try t.expectEqual(Event.@"power-unplug", power.update(true, false, false).?);
    try t.expectEqual(null, power.update(true, false, false));
    try t.expectEqual(Event.@"power-plug", power.update(true, true, false).?);
    // Unplugged when almost empty: one sound, the important one.
    try t.expectEqual(Event.@"battery-low", power.update(true, false, true).?);
    try t.expectEqual(null, power.update(true, false, false));
    try t.expectEqual(null, power.update(false, true, false));
}

test "sound policy: only confirmed volume changes the user asked for, coalesced, never while muted" {
    const t = std.testing;
    var volume: Volume = .{};
    try t.expectEqual(null, volume.confirmed(0.5, false, 0));
    // Another program changed it.
    try t.expectEqual(null, volume.confirmed(0.6, false, 5000));
    // Asked, then confirmed; the same level again is no change.
    try t.expectEqual(null, volume.asked(10_000));
    try t.expectEqual(null, volume.confirmed(0.6, false, 10_010));
    try t.expectEqual(Event.@"audio-volume-change", volume.confirmed(0.65, false, 10_020).?);
    try t.expectEqual(null, volume.confirmed(0.7, false, 10_050));
    try t.expectEqual(Event.@"audio-volume-change", volume.confirmed(0.75, false, 10_200).?);
    // Confirmed first, when Settings' word comes later.
    try t.expectEqual(null, volume.confirmed(0.8, false, 20_000));
    try t.expectEqual(Event.@"audio-volume-change", volume.asked(20_010).?);
    try t.expectEqual(null, volume.asked(20_400));
    // Muting is silent, unmuting is heard.
    try t.expectEqual(null, volume.confirmed(0.8, true, 20_410));
    _ = volume.asked(30_000);
    try t.expectEqual(Event.@"audio-volume-change", volume.confirmed(0.8, false, 30_010).?);
    try t.expectEqual(null, volume.confirmed(null, false, 30_300));
    try t.expectEqual(null, volume.confirmed(0.3, false, 30_310));
}

test "sound policy: device bursts are one sound and a returning console is silent" {
    const t = std.testing;
    var devices: Devices = .{};
    try t.expectEqual(Event.@"device-added", devices.changed(true, 0).?);
    try t.expectEqual(null, devices.changed(true, 40));
    try t.expectEqual(Event.@"device-removed", devices.changed(false, 60).?);
    devices.resumed(10_000);
    try t.expectEqual(null, devices.changed(true, 10_100));
    try t.expectEqual(null, devices.changed(true, 11_900));
    try t.expectEqual(Event.@"device-added", devices.changed(true, 12_000).?);
}

test "sound policy: notifications name safe events only" {
    const t = std.testing;
    try t.expectEqual(null, (Notice{ .suppress = true, .urgency = 2 }).event());
    try t.expectEqual(Event.@"message-new-email", (Notice{ .sound_name = "message-new-email" }).event().?);
    try t.expectEqual(Event.message, (Notice{ .sound_name = "message-sent-instant" }).event().?);
    try t.expectEqual(Event.@"dialog-information", (Notice{ .sound_name = "desktop-login" }).event().?);
    try t.expectEqual(Event.@"dialog-information", (Notice{ .sound_name = "/etc/passwd" }).event().?);
    try t.expectEqual(Event.@"dialog-warning", (Notice{ .urgency = 2 }).event().?);
    try t.expectEqual(Event.@"message-new-instant", (Notice{ .category = "im.received" }).event().?);
    try t.expectEqual(Event.@"dialog-information", (Notice{ .category = "image" }).event().?);
}
