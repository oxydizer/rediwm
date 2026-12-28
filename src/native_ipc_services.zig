//! IPC reads and controls owned by Clint's actual shell services. No Classic
//! compositor instance, test adapter, or fabricated service state.
const std = @import("std");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const A = std.mem.Allocator;
const Audio = @import("audio/pipewire.zig").AudioManager;
const Notifications = @import("notifications/native_manager.zig").Manager;
const sounds = @import("audio/sound_catalog.zig");

fn unlocked(context: *anyopaque) !*Host {
    const host = Host.from(context);
    const scene: *@import("native_scene").struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
    return host;
}

fn notifications(host: *Host) !*Notifications {
    if (host.preferences) |*prefs| if (prefs.notifications.daemon.len != 0) return error.NotificationsUnavailable;
    return &host.notifications;
}

/// Classic's filter and count rules, applied to native live retained
/// notifications. Clint's one preview is not a list of active Classic
/// toasts; dismissed and expired records in history do not count.
pub fn matches(host: *Host, condition: p.WaitCondition) ?bool {
    if (condition != .notification_count) return null;
    const mgr = notifications(host) catch return false;
    const args = condition.notification_count;
    var count: usize = 0;
    for (mgr.history.items) |record| {
        if (record.closed or record.quiet == null) continue;
        if (args.app_name) |app| if (!std.mem.eql(u8, record.app_name, app)) continue;
        if (args.summary) |summary| if (!std.mem.eql(u8, record.summary, summary)) continue;
        count += 1;
    }
    return if (args.count) |expected| count == expected else count > 0;
}

fn soundContext(host: *Host) !sounds.Context {
    const prefs = if (host.preferences) |*value| value else return error.Unavailable;
    return .{ .io = host.io, .environ = host.env, .prefs = &prefs.compositor };
}

pub fn query(context: *anyopaque, a: A, request: p.Request) !p.Response {
    const host = try unlocked(context);
    switch (request) {
        .get_notifications => return .{ .ok = .{ .notifications = try notificationData(try notifications(host), a) } },
        .get_theme => return themeData(host, a),
        .get_wallpaper => return wallpaperData(host),
        .get_sounds => return .{ .ok = .{ .sounds = try sounds.inspect(try soundContext(host), a) } },
        .theme_list => {
            const prefs = if (host.preferences) |*value| value else return error.Unavailable;
            const packs = try @import("config").theme_pack.list(a, host.io, host.env, prefs.path);
            var result: p.ResponsePayload = .{ .theme_packs = .{ .active = prefs.theme_base, .packs = &.{} } };
            const T = @typeInfo(@TypeOf(result.theme_packs.packs)).pointer.child;
            const rows = try a.alloc(T, packs.len);
            for (packs, rows) |pack, *row| row.* = .{ .id = pack.id, .name = pack.name, .version = pack.version, .user_installed = pack.user_installed };
            result.theme_packs.packs = rows;
            return .{ .ok = result };
        },
        .get_touchscreens => {
            var state: @import("ipc/protocol_settings.zig").State = .{};
            try @import("native_settings.zig").devices(host, a, &state);
            const rows = try a.alloc(p.TouchscreenData, state.touchscreens.len);
            for (state.touchscreens, rows) |device, *row| row.* = .{
                .id = device.persistent_id,
                .name = device.name,
                .configured_output = device.configured_output,
                .effective_output = if (device.target_output.len != 0) device.target_output else null,
                .mapping = std.meta.stringToEnum(@FieldType(p.TouchscreenData, "mapping"), @tagName(device.target)) orelse return error.Unsupported,
            };
            return .{ .ok = .{ .touchscreens = rows } };
        },
        else => return error.Unsupported,
    }
}

fn wallpaperData(host: *Host) !p.Response {
    const prefs = if (host.preferences) |*value| value else return error.Unavailable;
    const app = if (host.app) |*value| value else return error.Unavailable;
    const configured = prefs.compositor.wallpaper;
    const status = app.wallpaper_status;
    const current = if (status) |info|
        (if (info.configured) |saved| std.mem.eql(u8, configured, saved) else false) and
            (if (info.theme_base) |saved| std.mem.eql(u8, prefs.theme_base, saved) else false)
    else
        false;
    return .{ .ok = .{ .wallpaper = .{
        .configured = configured,
        .resolved_path = if (current) status.?.requested else null,
        .displayed_path = if (app.wallpaper != null and app.wallpaper_painted_revision == app.wallpaper_revision) (if (status) |info| info.loaded else null) else null,
        .loading = !current and !(if (status) |info| info.configured == null and info.failed else false),
        .failed = if (status) |info| info.failed and (current or info.configured == null) else false,
        .width = if (app.wallpaper) |image| @intCast(image.w) else null,
        .height = if (app.wallpaper) |image| @intCast(image.h) else null,
    } } };
}

fn themeData(host: *Host, a: A) !p.Response {
    const prefs = if (host.preferences) |*value| value else return error.Unavailable;
    const theme = @import("ui").theme;
    const names = @typeInfo(theme.Theme).@"struct".field_names;
    const entries = try a.alloc(p.ThemeToken, names.len);
    inline for (names, 0..) |name, i| {
        entries[i] = .{ .name = name };
        const value = @field(theme.global, name);
        const T = @FieldType(theme.Theme, name);
        if (T == [4]f32 or T == ?[4]f32) entries[i].color = value else if (T == []const u8) entries[i].text = value else if (T == bool) entries[i].boolean = value else if (@typeInfo(T) == .float) entries[i].number = value else if (@typeInfo(T) == .@"enum") entries[i].text = @tagName(value) else @compileError("unhandled theme token " ++ name);
    }
    return .{ .ok = .{ .theme = .{ .tokens = .{ .entries = entries }, .path = theme.resolvePath(host.env), .dark_mode = prefs.compositor.dark_mode } } };
}

fn notificationData(mgr: *Notifications, a: A) !p.GetNotificationsResult {
    const rows = try a.alloc(p.NotificationRecordData, mgr.history.items.len);
    for (mgr.history.items, rows) |record, *row| row.* = .{
        .id = record.id,
        .app_name = record.app_name,
        .summary = record.summary,
        .body = record.body,
        .app_icon = record.app_icon,
        .urgency = record.urgency,
        .time_ms = record.time_ms,
        .closed = record.closed,
        .close_reason = record.close_reason,
    };
    // Native presents at most one preview; retained history is not an active toast.
    var previews: []const p.ToastData = &.{};
    if (mgr.preview.id) |id| if (mgr.historyIndex(id)) |index| {
        const record = mgr.history.items[index];
        const row = try a.alloc(p.ToastData, 1);
        row[0] = .{
            .id = record.id,
            .app_name = record.app_name,
            .summary = record.summary,
            .body = record.body,
            .app_icon = record.app_icon,
            .urgency = record.urgency,
            .resident = if (record.quiet) |live| live.resident else false,
            .expire_at_ms = if (mgr.preview.phase == .showing) mgr.preview.deadline_ms else null,
            .closing = mgr.preview.phase == .folding,
        };
        previews = row;
    };
    return .{ .toasts = previews, .history = rows, .dnd = mgr.dnd };
}

fn audioData(mgr: *Audio, a: A) !p.AudioStateData {
    mgr.lock();
    defer mgr.unlock();
    var result: p.AudioStateData = .{ .master_volume = 0, .master_muted = false, .default_sink = "", .streams = &.{} };
    for (mgr.sinks.items) |sink| if (sink.is_default) {
        result.master_volume = sink.volume;
        result.master_muted = sink.muted;
        result.default_sink = try a.dupe(u8, sink.description);
        break;
    } else {};
    const streams = try a.alloc(p.SinkInputData, mgr.sink_inputs.items.len);
    for (mgr.sink_inputs.items, streams) |input, *stream| stream.* = .{
        .index = input.index,
        .name = try a.dupe(u8, input.name),
        .app_id = try a.dupe(u8, input.app_id),
        .pid = input.pid,
        .volume = input.volume,
        .muted = input.muted,
    };
    result.streams = streams;
    return result;
}

fn streamExists(mgr: *Audio, index: u32) bool {
    mgr.lock();
    defer mgr.unlock();
    for (mgr.sink_inputs.items) |input| if (input.index == index) return true;
    return false;
}

fn volumeValid(volume: f32) bool {
    return std.math.isFinite(volume) and volume >= 0 and volume <= 1;
}

pub fn action(context: *anyopaque, a: A, act: p.Action) !p.Response {
    const host = try unlocked(context);
    switch (act) {
        .stop_all_capture => {
            const scene: *@import("native_scene").struct_server = @ptrCast(@alignCast(host.server));
            if (!scene.presentation_available or scene.desktop_input == null) return error.Unsupported;
            // Retire the owned recorder before stopping external copy roles.
            // The native capture epoch rejects old sources and unpublished
            // frame tickets. No unrelated Wayland connection is destroyed.
            host.recording.stop();
            host.screenshot.retire();
            @import("c_native").desktop_stop_capture(host.server);
            return .{ .ok = .handled };
        },
        .play_sound => |args| {
            // Never spawn a player when the native sound manager was not
            // admitted (for example a nested session with inherited host
            // audio), disconnected, or no default device is known.
            const mgr = host.audio.manager orelse return error.AudioUnavailable;
            if (!mgr.connected() or !host.audio.available(.volume_up)) return error.AudioUnavailable;
            const argv = try sounds.playbackArgs(try soundContext(host), a, args.event);
            try @import("native_settings.zig").spawn(context, argv);
            // Native launches are queued; a PID is not assigned yet.
            return .{ .ok = .{ .sound_playback = .{ .event = args.event, .pid = null } } };
        },
        .get_audio_state, .set_master_volume, .toggle_mute, .set_app_volume, .set_app_mute => {
            const mgr = host.audio.manager orelse return error.AudioUnavailable;
            if (!mgr.connected()) return error.AudioUnavailable;
            switch (act) {
                .get_audio_state => return .{ .ok = .{ .audio_state = try audioData(mgr, a) } },
                .set_master_volume => |args| {
                    if (!volumeValid(args.volume)) return error.InvalidVolume;
                    if (!host.audio.available(.volume_up)) return error.AudioUnavailable;
                    mgr.setMasterVolume(args.volume);
                },
                .toggle_mute => if (!host.audio.hardware(.volume_mute)) return error.AudioUnavailable,
                .set_app_volume => |args| {
                    if (!volumeValid(args.volume)) return error.InvalidVolume;
                    if (!streamExists(mgr, args.index)) return error.UnknownAudioStream;
                    mgr.setSinkInputVolume(args.index, args.volume);
                },
                .set_app_mute => |args| {
                    if (!streamExists(mgr, args.index)) return error.UnknownAudioStream;
                    mgr.setSinkInputMute(args.index, args.muted);
                },
                else => unreachable,
            }
        },
        .dismiss_notification => |args| {
            const mgr = try notifications(host);
            const index = mgr.historyIndex(args.id) orelse return error.UnknownNotification;
            if (mgr.history.items[index].quiet == null) return error.UnknownNotification;
            const reason = args.reason orelse 2;
            if (reason < 1 or reason > 4) return error.InvalidRequest;
            mgr.closeNotification(args.id, reason);
        },
        .invoke_notification_action => |args| {
            const mgr = try notifications(host);
            if (mgr.locked) return error.SessionLocked;
            for (mgr.liveActions(args.id)) |entry| {
                if (!std.mem.eql(u8, entry.key, args.action_key)) continue;
                mgr.invokeAction(args.id, args.action_key);
                break;
            } else return error.UnknownNotificationAction;
        },
        .set_dnd => |args| (try notifications(host)).setDnd(args.enabled),
        .clear_notifications => (try notifications(host)).clearNotifications("all"),
        else => return error.Unsupported,
    }
    return .{ .ok = .handled };
}
