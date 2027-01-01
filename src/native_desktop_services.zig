//! Audio, power, input sources and network service callbacks.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const config = @import("config");
const watcher = @import("desktop/watcher.zig");
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const notificationChanged = Host.notificationChanged;
const notify = Host.notify;

pub fn mediaChanged(context: ?*anyopaque) void {
    const self = from(context);
    self.bar.dirty = true;
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
}

pub fn sourceSelect(context: *anyopaque, group: u32) bool {
    const self = from(context);
    return self.managed_seat and native.desktop_set_keyboard_group(self.server, group);
}

pub fn sourceChanged(context: *anyopaque) void {
    const self = from(context);
    @import("native_settings.zig").changed(self);
    self.bar.network_presence.input_sources = self.sources.list.len > 1;
    self.bar.sources.changed();
    if (self.guard) |guard| guard.setLayoutLabel(self.sources.activeLayoutLabel());
    notificationChanged(context);
}

pub fn updateSourceAuthorization(self: *Host) void {
    self.sources.authorize(self.managed_seat and native.desktop_keyboard_group_available(self.server));
    self.sources.authorizeMethods(native.desktop_hardware_active(self.server));
}

pub fn networkPresence(context: *anyopaque, presence: config.taskbar_items.Presence) void {
    const self = from(context);
    var next = presence;
    next.input_sources = self.bar.network_presence.input_sources;
    next.transfers = self.bar.network_presence.transfers;
    self.bar.network_presence = next;
    notificationChanged(context);
}

pub fn networkOffline(context: *anyopaque, offline: bool) void {
    const self = from(context);
    self.bar.network_offline = offline;
    notificationChanged(context);
}

pub fn networkInterested(context: *anyopaque) bool {
    return from(context).bar.network.open;
}

pub fn networkChanged(context: *anyopaque) void {
    const self = from(context);
    const available = if (self.network) |m| m.available else false;
    const availability_changed = available != self.network_last_available;
    self.network_last_available = available;
    if (self.bar.network.open) self.bar.network.changed();
    if (availability_changed or self.bar.network.open) notificationChanged(context);
}

pub fn profileManual(context: *anyopaque) void {
    const self = from(context);
    self.power_policy.mode.manual();
    if (self.power_profiles) |service| service.forgetAuto();
}

pub fn profileChanged(context: *anyopaque) void {
    const self = from(context);
    @import("native_settings.zig").changed(self);
    // The service may just have come.
    self.power_policy.update(self);
    self.bar.battery.changed();
    if (self.bar.battery.open) notificationChanged(context);
}

pub fn profileConfirmed(context: *anyopaque, profile: @import("power_profiles.zig").Profile) void {
    const self = from(context);
    self.power_policy.modeConfirmed(profile);
    self.bar.battery.failure = null;
}

pub fn profileFailed(context: *anyopaque, message: []const u8) void {
    const self = from(context);
    if (self.power_profiles) |manager| if (manager.failed_auto) {
        self.power_policy.modeFailed(message);
        @import("native_settings.zig").changed(self);
    };
    if (self.bar.battery.open) {
        self.bar.battery.failure = message;
        notificationChanged(context);
    } else if (self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server))) {
        notify(context, message);
    }
}

pub fn profileAnnounced(context: *anyopaque, profile: @import("power_profiles.zig").Profile) void {
    const self = from(context);
    if (self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server))) {
        self.osd.show(.{ .kind = .power_profile, .profile = profile }, @import("platform").clock.monotonicMs());
        notificationChanged(context);
    }
}

pub fn updateNetworkAuthorization(self: *Host) void {
    const allowed = self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server));
    if (self.bar.battery.can_change != allowed) {
        self.bar.battery.can_change = allowed;
        self.bar.battery.changed();
        self.bar.dirty = true;
    }
    if (self.bar.network.can_change != allowed) {
        self.bar.network.can_change = allowed;
        self.bar.network.changed();
        self.bar.dirty = true;
    }
}

pub fn batteryChanged(context: *anyopaque, state: @import("taskbar/battery.zig").State) void {
    const self = from(context);
    self.power_policy.update(self);
    @import("native_settings.zig").changed(self);
    _ = self.bar.applyBattery(state);
    const i18n = @import("i18n");
    var warned = false;
    defer if (state.valid) self.sounds.powerChanged(state.present, state.external_power, warned);
    switch (self.battery_warning.update(state)) {
        .none => {},
        .clear => {
            if (self.battery_warning_id) |id| self.notifications.closeNotification(id, 3);
            self.battery_warning_id = null;
        },
        .show => {
            var buf: [256]u8 = undefined;
            const body = i18n.fmt(&buf, i18n.tr("Battery is at {percent}%. Plug in your charger."), .{ .percent = state.percent.? }) catch i18n.tr("Plug in your charger.");
            self.battery_warning_id = self.notifications.postNotification("RediWM", 0, "battery-caution", i18n.tr("Low battery"), body, &.{}, 2, false, false, 0, "", null) catch blk: {
                self.battery_warning.notified = false;
                break :blk null;
            };
            warned = self.battery_warning_id != null;
        },
    }
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
}

pub fn audioChanged(context: ?*anyopaque) void {
    const self = from(context);
    @import("native_settings.zig").audioChanged(self);
    self.osd.refreshAudio(&self.audio.snapshot);
    @import("native_sounds.zig").audioChanged(self);
    self.bar.dirty = true;
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
}

pub fn audioKey(context: ?*anyopaque, code: u32) callconv(.c) bool {
    const self = from(context);
    const state = self.keys.xkb_state orelse return false;
    const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    const mods = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
    const action: config.keybinds.Action = if (self.preferences) |*prefs| blk: {
        break :blk prefs.lookupKeybind(mods, @fromBackingInt(sym)) orelse return false;
    } else blk: {
        if (mods.ctrl or mods.alt or mods.shift or mods.logo) return false;
        break :blk switch (sym) {
            c.XKB_KEY_XF86AudioRaiseVolume => .volume_up,
            c.XKB_KEY_XF86AudioLowerVolume => .volume_down,
            c.XKB_KEY_XF86AudioMute => .volume_mute,
            c.XKB_KEY_XF86AudioMicMute => .mic_mute,
            c.XKB_KEY_XF86MonBrightnessUp => .brightness_up,
            c.XKB_KEY_XF86MonBrightnessDown => .brightness_down,
            else => return false,
        };
    };
    // A client that inhibits shortcuts gets all but the hardware keys, and
    // those too while Settings records a shortcut.
    if (native.desktop_shortcuts_inhibitor(self.server)) |app| {
        const id = std.mem.span(app);
        if (!config.keybinds.isHardwareAction(action) or std.mem.eql(u8, id, "rediwm-settings") or std.mem.eql(u8, id, "rediwm-welcome")) return false;
    }
    const route = config.keybinds.routes.resolve(action);
    switch (route) {
        .undo => {
            // The user's while they drag or have a menu open, but no app's.
            undoLast(self) catch {};
            return true;
        },
        .input_source => |cycle| {
            self.updateSourceAuthorization();
            return self.sources.cycle(cycle == .next);
        },
        .power_profile => {
            self.updateNetworkAuthorization();
            const manager = self.power_profiles orelse return false;
            if (!self.bar.battery.can_change) return false;
            if (!manager.isAvailable() or manager.available.count() == 0) {
                manager.refreshConnection();
                return true;
            }
            manager.cycle();
            return true;
        },
        .tiling => |tiling| {
            const native_scene = @import("native_scene");
            const strip = switch (tiling) {
                .consume_left => native_scene.SHORTCUT_LAYOUT_CONSUME_LEFT,
                .consume_right => native_scene.SHORTCUT_LAYOUT_CONSUME_RIGHT,
                .cycle_column_width => native_scene.SHORTCUT_LAYOUT_CYCLE_WIDTH,
                else => return false,
            };
            @import("native_seat_windows.zig").shortcutStrip(@ptrCast(@alignCast(self.server)), strip) catch {};
            return true;
        },
        .layout_snapshot => |snapshot| {
            const saved = @import("native_saved_layout.zig");
            (switch (snapshot) {
                .save => |name| saved.request(self, .save, name),
                .restore => |name| saved.request(self, .restore, name),
            }) catch |err| @import("std").log.scoped(.config).warn("saved layout: {t}", .{err});
            return true;
        },
        .hardware => |hardware| switch (hardware) {
            .brightness => |step| {
                if (!self.brightnessAllowed()) return false;
                self.brightness.adjust(self, if (step == .increase) 1 else -1);
                return true;
            },
            .audio => {
                const mapped = @import("audio/native_service.zig").keyAction(route) orelse return false;
                if (!self.audio.hardware(mapped)) return false;
                if (@import("taskbar/native_osd.zig").audioState(&self.audio.snapshot, mapped == .mic_mute)) |feedback|
                    self.osd.show(feedback, @import("platform").clock.monotonicMs());
                return true;
            },
        },
        else => return false,
    }
}

/// Undoes the last layout change and shows what came back, or that nothing did.
pub fn undoLast(self: *Host) !void {
    const server: *@import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
    _ = try @import("native_seat_windows.zig").freeSeat(server);
    const undone = @import("native_layout_undo.zig").run(server);
    self.osd.show(.{ .kind = .undo, .undo_change = undone }, @import("platform").clock.monotonicMs());
}

pub fn mediaKey(context: ?*anyopaque, code: u32) callconv(.c) bool {
    const self = from(context);
    const state = self.keys.xkb_state orelse return false;
    const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
    const mods = .{ .ctrl = self.target.ctrl, .shift = self.target.shift, .alt = self.target.alt, .logo = logo };
    if (mods.ctrl or mods.shift or mods.alt or mods.logo) return false;
    const sym = c.xkb_state_key_get_one_sym(state, code + 8);
    if (self.preferences) |*prefs| if (prefs.lookupKeybind(mods, @fromBackingInt(sym)) != null) return false;
    const action = @import("media").keyAction(sym) orelse return false;
    return self.media.command(null, .{ .playback = action });
}

pub fn settingsBrightness(context: *anyopaque) @import("taskbar/native_settings.zig").BrightnessState {
    const self = from(context);
    if (!self.brightnessAllowed()) return .{};
    return .{ .level = self.brightness.level, .failed = self.brightness.failed };
}

pub fn querySettingsBrightness(context: *anyopaque) void {
    const self = from(context);
    if (self.brightnessAllowed()) self.brightness.query(self);
}

pub fn setSettingsBrightness(context: *anyopaque, level: f32) void {
    const self = from(context);
    if (self.brightnessAllowed()) self.brightness.set(self, level);
}

pub fn brightnessAllowed(self: *Host) bool {
    // Input ends a moment after the displays do when the session changes.
    return self.managed_seat and native.desktop_hardware_active(self.server) and native.desktop_in_front(self.server) and
        self.localLogin() and
        self.power != null and self.power.?.loginSessionId() != null;
}
