//! Opt-in nested desktop. The production App owns the model and painting.
//! The native server owns the display, event sources and scene node.
const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const kit = @import("app_kit");
const settings = kit.settings;
const config = @import("config");
const session_activation = @import("session/activation.zig");
const wl = kit.wayland.server.wl;
const scopes = @import("session/app_scope.zig");
const native_session = @import("native_session.zig");
pub const SettingsPortal = @import("session/native_settings_portal.zig");
const desktop = @import("desktop/app.zig");
const watcher = @import("desktop/watcher.zig");
const desktop_host = @import("desktop/host.zig");
const app_float = @import("app_float.zig");
const a = std.heap.c_allocator;
pub const gpa = @import("memory").gpa;

comptime {
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_headless.zig").frame_time_ns;
    _ = @import("native_headless.zig").native_wake_fd;
    _ = @import("native_nested.zig").native_activation_token;
    if (@import("native_options").kms) {
        _ = @import("native_direct_input.zig");
        _ = @import("native_direct_pointer.zig");
        _ = @import("native_direct_touch.zig");
        _ = @import("native_kms_modules.zig");
        _ = @import("native_kms.zig");
    }
}

const KeyTarget = keyboard_input.KeyTarget;
const Keys = keyboard_input.Keys;

const auth_enabled = @import("native_options").auth;
const Guard = @import("session/native_guard.zig");
const PowerLink = @import("session/power_link.zig");
const NativePower = @import("session/native_power_actions.zig").Manager;
const Bar = @import("taskbar/native.zig");
const backlight = @import("brightness.zig");
const NativeBrightness = backlight.For(Host, struct {
    pub fn allowed(host: *Host) bool {
        return host.brightnessAllowed();
    }
    pub fn active(host: *Host) bool {
        return allowed(host);
    }
    pub const automatic_helper = false;
    pub fn allowHelper(host: *Host) bool {
        // Never invoke a helper on a nested or unverified session. On a
        // verified active login the existing fallback has the same bounds.
        return allowed(host);
    }
    pub fn link(host: *Host) ?*PowerLink {
        return if (host.power) |*power| power else null;
    }
    pub fn closing(host: *Host) bool {
        return if (link(host)) |power| power.closing else true;
    }
    pub fn io(host: *Host) std.Io {
        return host.io;
    }
    pub fn loop(host: *Host) *wl.EventLoop {
        return host.loop;
    }
    pub fn allocator(_: *Host) std.mem.Allocator {
        return a;
    }
    pub fn manual(host: *Host) void {
        host.power_policy.screen.manual();
    }
    pub fn changed(host: *Host, kind: backlight.Kind, request: backlight.Request, level: ?f32) void {
        @import("native_settings.zig").changed(host);
        const device = if (kind == .keyboard) &host.keyboard_brightness else &host.brightness;
        if (request != .query and device.active_auto) {
            // Settings says if it failed. No notification at every login of a
            // computer without such a light.
            const policy = &host.power_policy;
            if (kind == .screen) Host.notificationChanged(host);
            return (if (kind == .keyboard) &policy.keyboard else &policy.screen).finished(device, level);
        }
        if (kind == .keyboard) return;
        if (level) |confirmed| {
            if (request == .steps and allowed(host)) host.osd.show(.{ .kind = .brightness, .level = confirmed }, @import("platform").clock.monotonicMs());
        }
        if (request != .query and level == null and allowed(host)) {
            _ = host.notifications.postNotification(@import("i18n").tr("Power"), 0, "", @import("i18n").tr("Brightness could not be changed. Check backlight support and permissions."), "", &.{}, 1, false, true, 4000, "", null) catch return;
        }
        Host.notificationChanged(host);
    }
});

const TransferClient = @import("transfers/client_core.zig").For(Host, TransferHooks);
const app_callbacks = @import("native_desktop_app.zig");
const session_callbacks = @import("native_desktop_session.zig");
const benchmark = @import("native_desktop_benchmark.zig");
const devices = @import("native_desktop_devices.zig");
const desktop_view = @import("native_desktop_view.zig");
const services = @import("native_desktop_services.zig");
const capture_host = @import("native_desktop_capture.zig");
const keyboard_input = @import("native_desktop_keyboard.zig");
const panel_callbacks = @import("native_desktop_panel.zig");
const TransferHooks = struct {
    pub const allocator = a;
    pub fn display(self: *Host) ?[]const u8 {
        return self.socket;
    }
    pub fn runtime(self: *Host) ?[]const u8 {
        return self.env.getPosix("XDG_RUNTIME_DIR");
    }
    pub fn loop(self: *Host) *wl.EventLoop {
        return self.loop;
    }
    pub fn activationToken(self: *Host) ?[]const u8 {
        if (!native.desktop_activation_token(self.server, &self.transfer_token, self.transfer_token.len)) return null;
        return std.mem.sliceTo(&self.transfer_token, 0);
    }
    pub fn openFallback(self: *Host, path: []const u8) void {
        const app = if (self.app) |*value| value else return;
        const token = app.beginLaunch();
        if (!app.worker.launchShortcut(.files_path, path, token)) app.endLaunch();
    }
    pub fn changed(self: *Host, model: *const @import("transfers/model.zig").Model) void {
        const client = self.transfer_client orelse return;
        const present = self.bar.network_presence.transfers;
        self.bar.applyTransfers(model, client.connection_epoch);
        if (present != self.bar.network_presence.transfers) @import("native_settings.zig").changed(self);
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }
};

pub const Host = struct {
    bar: Bar = .{},
    notifications: @import("notifications/native_manager.zig").Manager = .{ .allocator = a, .locked = true },
    preferences: ?config.loader.Config = null,
    config_reload: @import("native_config_reload.zig").State = .{},
    theme_lists_waiting: u8 = 0,
    services: ?*@import("systemd.zig").Client = null,
    /// rediwm-settings' connection to this desktop.
    ipc: ?*@import("ipc/native_server.zig") = null,
    session_locked: bool = false,
    wallpaper_receipt: @import("native_wallpaper_receipt.zig").State = .{},
    test_catalog_requested: bool = false,
    test_menu_painted: @import("native_menu_wait.zig").Painted = .{},
    fixture_launches: @import("native_launch_receipt.zig").Book = .{},
    /// Display settings on trial, not saved yet. Borrowed from the trial.
    output_trial: ?[]const config.loader.OutputConfig = null,
    /// Applied for a display tool, and waits for its first frames.
    output_shown: ?*@import("native_output_change.zig").Change = null,
    /// Radios as Settings' airplane mode found them.
    settings_bass: @import("ipc/protocol_settings.zig").Bass = .{},
    radios_before: @FieldType(@import("ipc/protocol_settings.zig").State, "radios_before") = null,
    accel_profile: config.types.AccelProfile = .flat,
    accel_curve: config.types.AccelCurve = undefined,
    cursor_theme: ?ui.xcursor.Theme = null,
    cursor_hypr: ?@import("native_cursor_theme.zig").Hypr = null,
    cursor_hypr_checked: bool = false,
    cursor_scaled: std.ArrayList(@import("native_cursor_theme.zig").Scaled) = .empty,
    io: std.Io,
    env: std.process.Environ,
    socket: []const u8,
    app: ?desktop.App = null,
    loop: *wl.EventLoop = undefined,
    server: *anyopaque = undefined,
    app_scopes: ?*scopes.Scopes = null,
    target: KeyTarget = undefined,
    keys: Keys = undefined,
    guard: ?*Guard = null,
    vault: @import("native_vault.zig").State = .{},
    polkit: @import("native_polkit.zig").State = .{},
    managed_seat: bool,
    supervised_session: bool = false,
    startup: @import("native_startup.zig") = .{},
    session_clients: native_session.Clients = .{},
    settings_portal: SettingsPortal.Service = .{},
    app_float_jobs: AppFloatJobs = .{},
    keep_awake: @import("native_keep_awake.zig") = .{},
    xserver: @import("native_xserver.zig") = .{},
    power: ?PowerLink = null,
    power_actions: ?NativePower = null,
    audio: @import("audio/native_service.zig") = .{},
    sounds: @import("audio/event_sounds.zig") = .{},
    lock_sound_quiet: @import("audio/sound_policy.zig").LockQuiet = .{},
    battery: @import("session/native_battery.zig") = .{},
    power_profiles: ?*@import("power_profiles.zig").Manager = null,
    battery_warning: @import("taskbar/battery.zig").Warning = .{},
    battery_warning_id: ?u32 = null,
    network: ?*@import("network/manager.zig").Manager = null,
    sources: @import("input_sources/native.zig") = .{},
    network_private: bool = false,
    network_last_available: bool = false,
    brightness: NativeBrightness = .{},
    keyboard_brightness: NativeBrightness = .{ .kind = .keyboard },
    power_policy: @import("native_power_policy.zig") = .{},
    osd: @import("taskbar/native_osd.zig") = .{},
    app_choice_area: native.struct_desktop_window_menu_geometry = .{},
    switcher_scroll: ui.anim.Anim = .{},
    switcher_icon_pending: bool = false,

    tooltip: @import("taskbar/native_tooltip.zig") = .{},
    media: @import("media/native_service.zig") = .{},
    screenshot: @import("native_screenshot_host.zig").Manager = .{},
    test_screenshot: @import("native_test_screenshot.zig").Manager = .{},
    recording: @import("native_recording.zig") = .{},
    /// `restore_layout` requests that have not been applied yet.
    layout_restores: u32 = 0,
    capture_disk: ?*@import("config_runtime/disk_lane.zig").For(Host) = null,
    capture_save_pending: bool = false,
    capture_save_override: ?bool = null,
    pointer_override: ?@import("native_pointer_preference.zig").Snapshot = null,
    pointer_pref_pending: bool = false,
    pointer_refresh_pending: bool = false,
    night_light: @import("native_night_light.zig").State = .{},
    keyboard_refresh_pending: bool = false,
    pointer_pref_failed: bool = false,
    emoji_target: native.struct_emoji_target = .{},
    emoji_note: ?u64 = null,
    readiness: session_activation.Readiness = .{},
    benchmark_fd: ?c_int = null,
    benchmark_source: ?*wl.EventSource = null,
    benchmark_recording: bool = false,
    benchmark_drag_id: u64 = 0,
    file_paste_pending: bool = false,
    text_paste: @import("clipboard_pipe.zig").Reader = .{},
    clipboard_writers: @import("clipboard_pipe.zig").WriterSet = .{},
    properties: @import("native_desktop_properties.zig") = .{},
    monitor_pending_until: i64 = 0,
    transfer_client: ?*TransferClient = null,
    transfer_token: [33]u8 = @splat(0),
    shell_ime: @import("native_shell_ime.zig").State = .{},
    text_paste_note: u64 = 0,
    text_paste_target: enum { note, start } = .note,
    icon_arena: std.heap.ArenaAllocator = .init(a),
    icon_service: ?*@import("icon_service.zig").IconService = null,
    icon_wake: ?*wl.EventSource = null,

    fn switcherFlow(context: ?*anyopaque, now: [*c]i64, backing: [*c]f32, shade: [*c]f32, accent: [*c]f32, radius: [*c]f32) callconv(.c) bool {
        const prefs = if (from(context).preferences) |*p| p else return false;
        if (prefs.compositor.switcher_style != .cover_flow) return false;
        now[0] = ui.anim.nowMs();
        const palette = ui.theme.shellPalette();
        const colors = palette.switcherColors();
        backing[0..4].* = colors.item_bg;
        shade[0..4].* = colors.bg;
        shade[3] = @floatCast(prefs.compositor.switcher_opacity * 0.82);
        accent[0..4].* = .{ palette.accent[0], palette.accent[1], palette.accent[2], 1 };
        radius[0] = ui.theme.global.radius_lg;
        return true;
    }

    fn switcherCircle(context: ?*anyopaque, now: [*c]i64, base: [*c]f32, accent: [*c]f32, background: [*c]bool) callconv(.c) bool {
        const prefs = if (from(context).preferences) |*p| p else return false;
        if (prefs.compositor.switcher_style != .circular) return false;
        now[0] = ui.anim.nowMs();
        background[0] = prefs.compositor.switcher_circle_bg;
        const colors = ui.theme.shellPalette().switcherColors();
        // As in Classic, interpolate straight colors before premultiplying.
        base[0..4].* = colors.item_border;
        accent[0..4].* = colors.selected_border;
        return true;
    }

    fn switcherSample(context: ?*anyopaque, selected: u32, opening: bool, moving: [*c]bool) callconv(.c) i32 {
        return @import("switcher/slide.zig").sample(&from(context).switcher_scroll, ui.anim.nowMs(), selected, opening, moving orelse unreachable);
    }

    pub fn from(context: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(context.?));
    }

    const vtable = blk: {
        var table = desktop_host.Host.none.vtable.*;
        table.newestWindow = newest;
        table.windowAppeared = appeared;
        table.bottomExclusion = bottom;
        table.notify = notify;
        table.publishSelection = publishSelection;
        table.paste = pasteFiles;
        table.copyText = copyText;
        table.pasteText = pasteText;
        table.cancelPaste = cancelPaste;
        table.launchAccepted = launchAccepted;
        table.propertiesExecutor = propertiesExecutor;
        break :blk table;
    };

    const propertiesExecutor = app_callbacks.propertiesExecutor;
    const newest = app_callbacks.newest;
    const appeared = app_callbacks.appeared;
    const bottom = app_callbacks.bottom;
    pub const notificationChanged = app_callbacks.notificationChanged;
    pub const notify = app_callbacks.notify;
    const publishSelection = app_callbacks.publishSelection;
    const pasteFiles = app_callbacks.pasteFiles;
    const copyText = app_callbacks.copyText;
    const pasteText = app_callbacks.pasteText;
    pub const pasted = app_callbacks.pasted;
    pub const copyStart = app_callbacks.copyStart;
    pub const pasteStart = app_callbacks.pasteStart;
    const cancelPaste = app_callbacks.cancelPaste;
    pub const launchAccepted = app_callbacks.launchAccepted;
    const clipboardRetire = app_callbacks.clipboardRetire;
    const clipboardSend = app_callbacks.clipboardSend;

    const x11Settings = session_callbacks.x11Settings;
    const startX11 = session_callbacks.startX11;
    const x11Display = session_callbacks.x11Display;
    const sessionReady = session_callbacks.sessionReady;
    const startupReached = session_callbacks.startupReached;
    const announceLock = session_callbacks.announceLock;
    const wantsInhibitor = session_callbacks.wantsInhibitor;
    const lockForSleep = session_callbacks.lockForSleep;
    const scheduleCover = session_callbacks.scheduleCover;
    const powerInspect = session_callbacks.powerInspect;
    const powerReset = session_callbacks.powerReset;
    const powerUnavailable = session_callbacks.powerUnavailable;
    const powerSessionResolved = session_callbacks.powerSessionResolved;
    const systemSleep = session_callbacks.systemSleep;
    const powerChanged = session_callbacks.powerChanged;
    pub const powerFailure = session_callbacks.powerFailure;
    pub const lockCovered = session_callbacks.lockCovered;
    const allowGlobal = session_callbacks.allowGlobal;
    const guardPaint = session_callbacks.guardPaint;
    const guardKey = session_callbacks.guardKey;
    const guardClear = session_callbacks.guardClear;
    pub const verifiedLogin = session_callbacks.verifiedLogin;
    pub const localLogin = session_callbacks.localLogin;

    pub const closeBenchmark = benchmark.closeBenchmark;
    pub const benchmarkReply = benchmark.benchmarkReply;
    pub const benchmarkFd = benchmark.benchmarkFd;

    pub const monitor = devices.monitor;
    const monitorSettings = devices.monitorSettings;
    const outputScale = devices.outputScale;
    const inputSettings = devices.inputSettings;
    const pointerInfo = devices.pointerInfo;
    const pointerSettings = devices.pointerSettings;
    const pointerMultiplier = devices.pointerMultiplier;
    const touchInfo = devices.touchInfo;
    const touchOutput = devices.touchOutput;
    pub const pointerInput = devices.pointerInput;
    const settingsPointer = devices.settingsPointer;
    const setSettingsPointer = devices.setSettingsPointer;
    pub const queuePointerPreference = devices.queuePointerPreference;
    pub const pointerPreferenceSaved = devices.pointerPreferenceSaved;

    const startIcons = desktop_view.startIcons;
    const stopIcons = desktop_view.stopIcons;
    pub const reloadIcons = desktop_view.reloadIcons;
    pub const refreshSources = desktop_view.refreshSources;
    pub const step = desktop_view.step;
    pub const paint = desktop_view.paint;
    pub const menuPaint = desktop_view.menuPaint;
    pub const menuPaintPhysical = desktop_view.menuPaintPhysical;
    pub const paintLayer = desktop_view.paintLayer;
    pub const motion = desktop_view.motion;
    pub const button = desktop_view.button;
    const keymap = desktop_view.keymap;
    pub const modifiers = desktop_view.modifiers;
    const repeatInfo = desktop_view.repeatInfo;

    pub fn init(self: *Host) !void {
        self.screenshot.port = .{ .server = self.server, .loop = self.loop, .io = self.io, .env = self.env, .context = self, .changed = captureChanged, .report = captureReport };
        self.recording.port = .{ .server = self.server, .loop = self.loop, .io = self.io, .env = self.env, .context = self, .history = &self.screenshot.history, .changed = captureChanged, .report = recordingReport, .scope = recordingScope };
        settings.loadTheme(a, self.io, self.env);
        if (auth_enabled) self.guard = try Guard.create(self.server, self.loop, ui.compose.localeFromEnviron(self.env));
        errdefer if (auth_enabled) self.guard.?.destroy();
        self.bar.init(self.io, self.env, if (self.preferences) |*prefs| prefs else null);
        // Private physical A/B only; the normal native desktop uses a
        // static charging icon and has no decoration-only deadline.
        self.bar.configureBatteryDiagnostic(self.env.getPosix("REDIWM_NATIVE_BATTERY_DIAGNOSTIC"), self.managed_seat and self.supervised_session, std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1"), std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_ORIGIN_PROBE") orelse "", "1"));
        self.bar.capture_history = &self.screenshot.history;
        self.bar.recording = &self.recording;
        self.bar.power_menu.allow_lock = auth_enabled;
        errdefer self.bar.deinit();
        self.startIcons() catch |err| std.log.warn("native icon service unavailable: {t}", .{err});
        errdefer self.stopIcons();
        if (scopes.enabledFor(self.env.getPosix("REDIWM_APP_SCOPES"), self.verifiedLogin()))
            self.app_scopes = try scopes.Scopes.create(a, self.loop, self.env);
        errdefer if (self.app_scopes) |scope| scope.destroy();
        var child_env = try native_session.childEnvironment(self.env, if (self.preferences) |*prefs| prefs else null, self.socket, self.managed_seat, self.app_scopes != null);
        errdefer child_env.deinit();
        const worker = try watcher.Worker.initNative(self.io, self.env, child_env);
        if (self.icon_service) |service| worker.updateTheme(service.cfg);
        self.app = .{ .worker = worker, .host = .{ .ctx = self, .vtable = &vtable } };
        if (self.bar.sections.shown(.transfers)) self.startTransfers();
        self.target = .{ .model = &self.app.?, .bar = &self.bar, .host = self };
        self.keys = .{ .app = &self.target, .locale = ui.compose.localeFromEnviron(self.env) };
        self.sources.init(self.loop, .{ .context = self, .changed = sourceChanged, .change_group = sourceSelect });
        self.bar.sources.model = &self.sources;
        self.sources.startMethods(self.env, self.managed_seat);
        self.bar.tray.context = self;
        self.bar.tray.changed = notificationChanged;
        if (self.bar.sections.shown(.tray)) self.bar.tray.start(self.loop, self.env, self.managed_seat);
        self.notifications.context = self;
        self.notifications.changed = notificationChanged;
        self.notifications.activation_token = notificationActivationToken;
        self.notifications.heard = @import("native_sounds.zig").notificationHeard;
        @import("native_sounds.zig").start(self) catch |err| std.log.warn("event sounds are off: {t}", .{err});
        self.bar.notices.manager = &self.notifications;
        var external_daemon = false;
        if (self.preferences) |*prefs| {
            self.notifications.rules = prefs.notification_rules;
            self.notifications.dnd = prefs.notifications.dnd;
            external_daemon = prefs.notifications.daemon.len != 0;
        }
        // If the user hid the only entrance to retained notifications, do
        // not take ownership of the desktop-wide name.
        if (self.bar.sections.shown(.notifications)) self.notifications.connect(self.loop, self.env, external_daemon) catch |err|
            std.log.warn("native notification service unavailable: {t}", .{err});
        if (self.preferences) |*prefs| {
            self.battery_warning.threshold = prefs.power.low_battery_percent;
            self.battery.wanted_limit = .init(prefs.power.chargeLimit());
            self.power_policy.power = prefs.power;
        }
        self.battery.start(self.io, self.loop, self.managed_seat, .{ .context = self, .changed = batteryChanged }) catch |err|
            std.log.warn("native battery observation unavailable: {t}", .{err});
        const network_view = @import("taskbar/native_network.zig");
        const network_address = self.env.getPosix("DBUS_SYSTEM_BUS_ADDRESS");
        const explicit_bus = @import("session/launch_policy.zig").isTruthy(self.env.getPosix("REDIWM_FORCE_DBUS"));
        self.network_private = !self.managed_seat and network_view.allowed(false, explicit_bus, network_address, self.env.getPosix("XDG_RUNTIME_DIR"));
        if (self.managed_seat or self.network_private) {
            self.network = @import("network/manager.zig").Manager.create(.{
                .loop = self.loop,
                .env = self.env,
                .context = self,
                .presenceChanged = networkPresence,
                .offlineChanged = networkOffline,
                .refresh = networkChanged,
                .interested = networkInterested,
                .async_connect = true,
            }) catch null;
            self.bar.network.manager = self.network;
            self.bar.network.can_change = self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server));
            self.power_profiles = @import("power_profiles.zig").Manager.create(.{
                .loop = self.loop,
                .env = self.env,
                .context = self,
                .manual = profileManual,
                .refresh = profileChanged,
                .failed = profileFailed,
                .ready = profileChanged,
                .confirmed = profileConfirmed,
                .announce = profileAnnounced,
                .async_connect = true,
            }, a) catch null;
            self.bar.battery.manager = self.power_profiles;
            self.bar.battery.can_change = self.bar.network.can_change;
        }
        self.bar.volume.service = &self.audio;
        if (@import("native_settings.zig").installed()) self.bar.settings_app = .{ .context = self, .open = @import("native_settings.zig").open };
        self.bar.settings.service = &self.audio;
        self.bar.settings.brightness = .{ .context = self, .read = settingsBrightness, .query = querySettingsBrightness, .set = setSettingsBrightness };
        self.bar.settings.pointer_port = .{ .context = self, .read = settingsPointer, .set = setSettingsPointer };
        self.bar.volume.media_service = &self.media;
        self.audio.context = self;
        self.audio.changed = audioChanged;
        self.audio.asked = @import("native_sounds.zig").volumeAsked;
        self.audio.start(a, self.loop, self.env, self.managed_seat, self.verifiedLogin()) catch |err|
            std.log.warn("native audio unavailable: {t}", .{err});
        self.media.context = self;
        self.media.changed = mediaChanged;
        self.media.start(a, self.loop, self.env, self.managed_seat) catch |err|
            std.log.warn("native media unavailable: {t}", .{err});
        // Only an authenticated, seat-managed backend participates in
        // system sleep. Never claim inhibitors from a nested desktop.
        const fixture_policy = @import("session/launch_policy.zig");
        const fixture_no_login = fixture_policy.fixtureDisablesService(self.env, "REDIWM_TEST_NO_LOGIN_MANAGER", self.verifiedLogin() or !fixture_policy.simulatedKmsFixture(self.env));
        if (auth_enabled and self.managed_seat and !fixture_no_login) {
            self.power = .{
                .allocator = a,
                .loop = self.loop,
                .environ = self.env,
                .session_id = self.env.getPosix("REDIWM_LOGIN_SESSION"),
                .context = self,
                .wants = wantsInhibitor,
                .lock = lockForSleep,
                .schedule = scheduleCover,
                .inspect = powerInspect,
                .reset = powerReset,
                .unavailable = powerUnavailable,
                .session_resolved = powerSessionResolved,
                .sleep = systemSleep,
            };
            self.power_actions = .{
                .allocator = a,
                .io = self.io,
                .link = &self.power.?,
                .context = self,
                .report_failure = powerFailure,
                .changed = powerChanged,
                .managed_login = self.localLogin(),
            };
            self.bar.power_menu.service = &self.power_actions.?;
            _ = self.power.?.connection() catch |err| {
                std.log.warn("native login manager unavailable: {t}", .{err});
            };
            self.power_policy.start(self);
        }
        // Begin before activation publication or autostart can launch a client.
        self.keep_awake.start(self) catch |err| std.log.warn("apps cannot keep the session awake: {t}", .{err});
        self.settings_portal.start(self.verifiedLogin(), self.loop, self.io, self.env, if (self.preferences) |*prefs| prefs.compositor.dark_mode else false, session_callbacks.chooserHost(self), session_callbacks.folderHost(self)) catch |err|
            std.log.warn("native Settings portal unavailable: {t}", .{err});
    }

    pub fn startTransfers(self: *Host) void {
        self.transfer_client = TransferClient.create(self) catch |err| {
            std.log.warn("native Transfers subscriber unavailable: {t}", .{err});
            return;
        };
        const client = self.transfer_client.?;
        self.bar.applyTransfers(&client.model, client.connection_epoch);
    }

    pub fn start(context: ?*anyopaque, loop: ?*anyopaque, server: ?*anyopaque) callconv(.c) c_int {
        const self = from(context);
        self.server = server.?;
        self.loop = @ptrCast(@alignCast(loop.?));
        self.init() catch |err| {
            std.log.err("starting native desktop: {s}", .{@errorName(err)});
            return -1;
        };
        if (self.preferences) |*prefs| {
            // Canvas is not here yet, and not an alias for a different policy.
            self.config_reload.saved_mode = prefs.compositor.desktop_mode;
            native.desktop_layout_set_scrolling(self.server, prefs.compositor.desktop_mode == .scrolling);
            native.desktop_layout_set(self.server, prefs.compositor.desktop_mode.tiled());
        }
        const reload = @import("native_config_reload.zig");
        @import("native_night_light.zig").update(self);
        reload.start(self) catch |err| std.log.warn("saved settings are not followed: {t}", .{err});
        @import("native_settings.zig").start(self) catch |err| std.log.warn("the Settings connection is unavailable: {t}", .{err});
        return self.app.?.worker.wake_main;
    }

    const mediaChanged = services.mediaChanged;
    const sourceSelect = services.sourceSelect;
    const sourceChanged = services.sourceChanged;
    pub const updateSourceAuthorization = services.updateSourceAuthorization;
    const networkPresence = services.networkPresence;
    const networkOffline = services.networkOffline;
    const networkInterested = services.networkInterested;
    const networkChanged = services.networkChanged;
    const profileManual = services.profileManual;
    const profileChanged = services.profileChanged;
    const profileConfirmed = services.profileConfirmed;
    const profileFailed = services.profileFailed;
    const profileAnnounced = services.profileAnnounced;
    pub const updateNetworkAuthorization = services.updateNetworkAuthorization;
    const batteryChanged = services.batteryChanged;
    const audioChanged = services.audioChanged;
    const audioKey = services.audioKey;
    const mediaKey = services.mediaKey;
    const settingsBrightness = services.settingsBrightness;
    const querySettingsBrightness = services.querySettingsBrightness;
    const setSettingsBrightness = services.setSettingsBrightness;
    pub const brightnessAllowed = services.brightnessAllowed;

    const captureChanged = capture_host.captureChanged;
    pub const captureReport = capture_host.captureReport;
    pub const recordingReport = capture_host.recordingReport;
    const recordingScope = capture_host.recordingScope;
    pub const ensureCaptureDisk = capture_host.ensureCaptureDisk;
    pub const queueRecording = capture_host.queueRecording;
    pub const recordingPrepared = capture_host.recordingPrepared;
    pub const captureSaveValue = capture_host.captureSaveValue;
    pub const queueCapturePreference = capture_host.queueCapturePreference;
    pub const capturePreferenceSaved = capture_host.capturePreferenceSaved;
    const captureOpen = capture_host.captureOpen;
    const recordingToggle = capture_host.recordingToggle;
    pub const pickerStillValid = capture_host.pickerStillValid;
    const capturePickerOpen = capture_host.capturePickerOpen;
    const capturePickerHead = capture_host.capturePickerHead;

    fn windowGap(context: ?*anyopaque) callconv(.c) u32 {
        const self = from(context);
        return if (self.preferences) |*prefs| prefs.compositor.windowGap() else if (native.desktop_layout_enabled(self.server)) 8 else 0;
    }

    fn stripPreferences(context: ?*anyopaque, output: [*c]const u8, out: [*c]native.struct_desktop_strip_preferences) callconv(.c) void {
        const self = from(context);
        const prefs = if (self.preferences) |*value| value else return;
        const cfg = &prefs.compositor;
        out.*.width = cfg.scroll_column_width;
        out.*.pan_speed = prefs.input.pan_speed;
        out.*.border_seams = cfg.window_controls == .border;
        out.*.center = switch (cfg.scroll_center) {
            .never => native.STRIP_CENTER_NEVER,
            .on_overflow => native.STRIP_CENTER_ON_OVERFLOW,
            .always => native.STRIP_CENTER_ALWAYS,
        };
        out.*.width_count = @min(cfg.scroll_column_width_count, out.*.widths.len);
        for (cfg.scroll_column_widths[0..out.*.width_count], 0..) |width, i| out.*.widths[i] = width;
        for (prefs.outputs) |*record| if (std.mem.eql(u8, record.name, std.mem.span(output))) {
            out.*.direction = switch (record.scroll_direction) {
                .auto => native.STRIP_AUTO,
                .horizontal => native.STRIP_HORIZONTAL,
                .vertical => native.STRIP_VERTICAL,
            };
            break;
        };
    }

    fn allowTearing(context: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        return if (self.preferences) |*prefs| prefs.compositor.allow_tearing else false;
    }

    fn snapToEdges(context: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        return if (self.preferences) |*prefs| prefs.compositor.snap_to_edges else true;
    }

    fn floatApp(context: ?*anyopaque, app_id: [*c]const u8) callconv(.c) bool {
        const self = from(context);
        const prefs = if (self.preferences) |*value| value else return false;
        if (app_id == null) return false;
        const id = std.mem.span(app_id);
        for (prefs.compositor.floating_apps) |pattern| {
            if (config.window_rules.matchGlob(pattern, id)) return true;
        }
        return false;
    }

    fn floatChoice(context: ?*anyopaque, app_id: [*c]const u8) callconv(.c) c_int {
        const self = from(context);
        if (app_id == null) return 0;
        const floats = app_float.lookup(.{ .io = self.io, .environ = self.env }, std.mem.span(app_id)) orelse return 0;
        return if (floats) 1 else -1;
    }

    const AppFloatJobs = @import("app_float_jobs.zig").Manager(Host, struct {
        pub fn context(self: *Host) app_float.Context {
            return .{ .io = self.io, .environ = self.env };
        }

        pub fn loop(self: *Host) *wl.EventLoop {
            return self.loop;
        }

        pub fn manager(self: *Host) *AppFloatJobs {
            return &self.app_float_jobs;
        }

        /// The next scene pass lays the app's open windows out again; one
        /// floated or tiled by hand keeps its own choice.
        pub fn saved(self: *Host, app_id: []const u8, from_window: u64, action: app_float.Action) void {
            native.desktop_repaint(self.server);
            if (self.session_locked) return;
            const entry = @import("start_menu/applications.zig").entryForAppId(self.bar.catalog, app_id);
            self.app_choice_area = .{};
            _ = native.desktop_window_area(self.server, from_window, &self.app_choice_area);
            self.osd.show(.{ .kind = .app_choice, .app_choice = .init(action, if (entry) |found| found.name else app_id) }, ui.anim.nowMs());
            if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
        }
    });

    fn saveFloatChoice(context: ?*anyopaque, app_id: [*c]const u8, window: u64, choice: c_int) callconv(.c) void {
        const self = from(context);
        if (app_id == null) return;
        const action: app_float.Action = if (choice > 0) .always_float else if (choice < 0) .always_tile else .forget;
        self.app_float_jobs.submit(self, std.mem.span(app_id), window, action) catch |err|
            std.log.scoped(.tiling).warn("could not queue the floating choice: {s}", .{@errorName(err)});
    }

    fn windowRules(context: ?*anyopaque, app_id: [*c]const u8, title: [*c]const u8, dialog: bool) callconv(.c) u32 {
        const self = from(context);
        const rules: []const config.window_rules.WindowRule = if (self.preferences) |*prefs| prefs.window_rules else &.{};
        return windowRuleFlags(rules, .{
            .app_id = if (app_id == null) "" else std.mem.span(app_id),
            .title = if (title == null) "" else std.mem.span(title),
            .dialog = dialog,
        });
    }

    fn windowOpenRules(context: ?*anyopaque, app_id: [*c]const u8, title: [*c]const u8, dialog: bool, out: [*c]native.struct_window_open_rules) callconv(.c) void {
        const self = from(context);
        out.* = openRules(if (self.preferences) |*prefs| prefs.window_rules else &.{}, .{
            .app_id = if (app_id == null) "" else std.mem.span(app_id),
            .title = if (title == null) "" else std.mem.span(title),
            .dialog = dialog,
        });
    }

    const shortcut = keyboard_input.shortcut;
    pub const launchShortcut = keyboard_input.launchShortcut;
    const shellShortcut = keyboard_input.shellShortcut;
    const imeField = keyboard_input.imeField;
    const imeClear = keyboard_input.imeClear;
    const imeApply = keyboard_input.imeApply;
    const imeOffer = keyboard_input.imeOffer;
    const imeKey = keyboard_input.imeKey;
    pub const key = keyboard_input.key;
    const blur = keyboard_input.blur;
    const emojiOpen = keyboard_input.emojiOpen;
    pub const pasteKeys = keyboard_input.pasteKeys;
    pub const runEmojiSelection = keyboard_input.runEmojiSelection;

    const panelStep = panel_callbacks.panelStep;
    pub const tooltipTarget = panel_callbacks.tooltipTarget;
    const tooltipStep = panel_callbacks.tooltipStep;
    const tooltipPaint = panel_callbacks.tooltipPaint;
    const tooltipVisible = panel_callbacks.tooltipVisible;
    const osdStep = panel_callbacks.osdStep;
    const osdPaint = panel_callbacks.osdPaint;
    const panelVisibility = panel_callbacks.panelVisibility;
    pub const menuOpen = panel_callbacks.menuOpen;
    pub const menuVisible = panel_callbacks.menuVisible;
    const menuScrim = panel_callbacks.menuScrim;
    const menuTipPaint = panel_callbacks.menuTipPaint;
    const panelPaint = panel_callbacks.panelPaint;
    const panelPaintPhysical = panel_callbacks.panelPaintPhysical;
    const panelMotion = panel_callbacks.panelMotion;
    const panelScroll = panel_callbacks.panelScroll;
    const panelButton = panel_callbacks.panelButton;
    pub const setNativeLayout = panel_callbacks.setNativeLayout;
    pub const setNativeMode = panel_callbacks.setNativeMode;
    pub const runWorkspaceSelection = panel_callbacks.runWorkspaceSelection;
    pub const runTransferIntent = panel_callbacks.runTransferIntent;
    pub const runPowerSelection = panel_callbacks.runPowerSelection;
    pub const notifyPowerUnavailable = panel_callbacks.notifyPowerUnavailable;
    pub const bind = panel_callbacks.bind;
    pub const attach = panel_callbacks.attach;
    const unbind = panel_callbacks.unbind;

    pub fn stop(context: ?*anyopaque) callconv(.c) void {
        const self = from(context);
        const app = &self.app.?;
        self.vault.ready = false;
        @import("native_vault.zig").stop(self);
        @import("native_polkit.zig").stop(self);
        @import("native_config_reload.zig").stop(self);
        if (@import("native_options").test_capture) @import("native_test_screenshot.zig").Manager.deinit(self);
        @import("native_night_light.zig").stop(self);
        if (self.ipc) |ipc| ipc.destroy();
        self.ipc = null;
        self.sounds.deinit();
        self.properties.retire();
        self.text_paste.cancel();
        self.clipboard_writers.cancel();
        self.closeBenchmark();
        self.recording.deinit();
        self.screenshot.deinit();
        @import("native_output_change.zig").abandon(self);
        if (self.capture_disk) |disk| disk.destroy();
        self.capture_disk = null;
        self.readiness.deinit();
        self.session_clients.deinit();
        self.settings_portal.deinit();
        self.app_float_jobs.finish(self);
        self.keep_awake.deinit();
        @import("native_services.zig").stop(self);
        if (@import("native_options").xwayland) self.xserver.deinit();
        if (self.power_actions) |*actions| actions.deinit();
        self.power_policy.deinit();
        self.brightness.deinit(self);
        self.keyboard_brightness.deinit(self);
        if (self.power) |*power| power.deinit();
        if (auth_enabled) self.guard.?.destroy();
        self.keys.deinit();
        self.bar.applyTransfers(null, 0);
        if (self.transfer_client) |client| client.destroy();
        self.transfer_client = null;
        self.bar.tray.stop();
        self.bar.sources.dismiss();
        self.bar.sources.model = null;
        self.sources.deinit();
        self.battery.deinit();
        self.bar.battery.dismiss();
        self.bar.battery.manager = null;
        if (self.power_profiles) |manager| manager.deinit();
        self.power_profiles = null;
        self.bar.network.dismiss();
        if (self.network) |manager| manager.destroy();
        self.bar.network.manager = null;
        self.network = null;
        self.notifications.deinit();
        self.media.deinit();
        self.audio.deinit();
        self.bar.deinit();
        self.stopIcons();
        @import("native_cursor_theme.zig").deinit(self);
        const worker = app.worker;
        app.deinit();
        worker.stopAndJoin();
        desktop_host.takeChildren(worker, self, self.loop);
        worker.deinit();
        if (self.app_scopes) |scope| scope.destroy();
        self.app = null;
    }

    pub fn deinit() void {
        watcher.deinitIcons();
        @import("icon_cache.zig").deinit();
        settings.deinitTheme();
        ui.shell_icons.deinit();
        ui.text.deinit();
        if (@import("memory").deinit()) std.log.err("native desktop memory leaks reported above", .{});
    }
};

pub fn main(init: std.process.Init) u8 {
    session_activation.setSessionFdInheritance(init.minimal.environ, false);
    // Clipboard writes may race a receiver closing its descriptor.
    @import("platform").process.ignoreBrokenPipes();
    var args = init.minimal.args.vector;
    const X11 = @import("session/native_x11.zig").Mode;
    var x11: X11 = if (@import("native_options").xwayland and args.len >= 4) X11.fromFlag(std.mem.span(args[1])) else .off;
    if (x11 != .off) args = args[1..];
    var sockets = [3]c_int{ -1, -1, -1 };
    if (x11 == .off and @import("native_options").xwayland and args.len >= 6 and std.mem.eql(u8, std.mem.span(args[1]), "--xwayland-fds")) {
        for (&sockets, args[2..5], 0..) |*fd, arg, i| {
            fd.* = std.fmt.parseInt(c_int, std.mem.span(arg), 10) catch return 2;
            if (fd.* < 3 or std.mem.indexOfScalar(c_int, sockets[0..i], fd.*) != null) return 2;
            if (std.posix.system.fcntl(fd.*, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return 2;
        }
        args = args[4..];
    }
    const env = init.minimal.environ;
    const kms = @import("native_options").kms;
    const native_launch = @import("session/native_launch.zig");
    const supervised = args.len == 1 and session_activation.nativeSupervisorFd(env) != null;
    const target: ?native_launch.Target = if (supervised)
        native_launch.fromSelectors(env.getPosix("REDIWM_NATIVE_PARENT"), env.getPosix("REDIWM_NATIVE_CARD"), kms) catch return 2
    else
        null;
    const parent = if (target) |selection| switch (selection) {
        .nested => |name| name,
        .seat_card => null,
    } else null;
    const supervised_card = if (target) |selection| switch (selection) {
        .nested => null,
        .seat_card => |path| path,
    } else null;
    if (supervised) {
        x11 = X11.fromSession(env);
        if (x11 != .off and !@import("native_options").xwayland) return 2;
    }
    if (@import("native_options").vulkan_sibling and supervised_card == null) return 2;
    const inherited = kms and args.len == 4 and std.mem.eql(u8, std.mem.span(args[1]), "--drm-fd");
    const managed = kms and (supervised_card != null or (args.len == 4 and std.mem.eql(u8, std.mem.span(args[1]), "--seat-card")));
    if (!supervised and !inherited and !managed and args.len != 3) {
        std.debug.print("usage: rediwm-native-desktop PARENT native-NAME\n", .{});
        if (@import("native_options").xwayland) std.debug.print("       prepend --xwayland, --xwayland-gl or --xwayland-fds WAYLAND WM READY\n", .{});
        if (kms) std.debug.print("       rediwm-native-desktop (--drm-fd FD | --seat-card PATH) native-NAME\n", .{});
        return 2;
    }
    if (std.c.getuid() == 0 or std.c.geteuid() == 0) return 1;
    // A crashed process can leave its socket inode behind. Give each
    // supervisor generation a distinct name instead of unlinking a peer.
    var name: [48]u8 = undefined;
    const socket = if (supervised)
        std.fmt.bufPrintSentinel(&name, "native-session-{d}", .{@import("c").getpid()}, 0) catch return 1
    else
        std.mem.span(args[args.len - 1]);
    var host = Host{ .startup = .init(env), .io = init.io, .env = env, .socket = socket, .managed_seat = managed, .supervised_session = supervised };
    host.xserver.launch.glamor = x11 == .gl;
    if (env.getPosix("REDIWM_NATIVE_BENCH_FD")) |value| {
        // Only a deliberately isolated supervised KMS launch may opt in.
        // The peer must be the harness that created this SOCK_SEQPACKET.
        if (!supervised or !managed or x11 != .gl or host.verifiedLogin() or
            !std.mem.eql(u8, env.getPosix("REDIWM_IMPORT_ACTIVATION_ENV") orelse "", "0")) return 2;
        const fd = std.fmt.parseInt(c_int, value, 10) catch return 2;
        const pid_value = env.getPosix("REDIWM_NATIVE_BENCH_PID") orelse return 2;
        const pid = std.fmt.parseInt(std.posix.pid_t, pid_value, 10) catch return 2;
        if (!@import("session/native_supervisor_channel.zig").matches(fd, pid, std.c.getuid())) return 2;
        if (std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return 2;
        host.benchmark_fd = fd;
    }
    defer Host.deinit();
    @import("cursor_theme.zig").init(a, init.io);
    defer @import("cursor_theme.zig").deinit(a);
    defer host.properties.finish();
    host.preferences = native_session.loadPreferences(env, init.io);
    app_float.preload(.{ .io = init.io, .environ = env });
    defer if (host.preferences) |*prefs| prefs.deinit();
    defer @import("native_config_reload.zig").deinit(&host);
    native_session.applyRegion(env, if (host.preferences) |*prefs| prefs else null);
    const callbacks = native.struct_desktop_host{
        .context = &host,
        .startup = Host.startupReached,
        .clipboard_limit = kit.window.clipboard_limit,
        .clipboard_send = Host.clipboardSend,
        .clipboard_retire = Host.clipboardRetire,
        .x11_settings = if (@import("native_options").xwayland) Host.x11Settings else null,
        .start_x11 = if (@import("native_options").xwayland and x11 != .off) Host.startX11 else null,
        .x11_display = if (@import("native_options").xwayland and x11 != .off) Host.x11Display else null,
        .xwayland_fd = sockets[0],
        .wm_fd = sockets[1],
        .ready_fd = sockets[2],
        .startup_locked = supervised and session_activation.takeLockRequest(host.env),
        .gpu_started = if (@import("native_options").vulkan_sibling) session_callbacks.vulkanStarted else null,
        .gpu_wait = if (@import("native_options").vulkan_sibling) session_callbacks.vulkanWait else null,
        .session_ready = if (supervised) Host.sessionReady else null,
        .announce_lock = Host.announceLock,
        .guard_paint = Host.guardPaint,
        .vault_shortcut = @import("native_vault.zig").shortcut,
        .polkit_cancel = @import("native_polkit.zig").cancel,
        .polkit_key = @import("native_polkit.zig").key,
        .guard_key = if (auth_enabled) Host.guardKey else null,
        .guard_clear = if (auth_enabled) Host.guardClear else null,
        .lock_covered = if (auth_enabled) Host.lockCovered else null,
        .start = Host.start,
        .stop = Host.stop,
        .allow_global = Host.allowGlobal,
        .monitor_settings = Host.monitorSettings,
        .output_scale = Host.outputScale,
        .output_gamma = @import("native_night_light.zig").table,
        .input_settings = Host.inputSettings,
        .cursor_shape = @import("native_cursor_theme.zig").shape,
        .pointer_info = if (kms) Host.pointerInfo else null,
        .pointer_settings = if (kms) Host.pointerSettings else null,
        .pointer_multiplier = if (kms) Host.pointerMultiplier else null,
        .touch_info = if (kms) Host.touchInfo else null,
        .touch_output = if (kms) Host.touchOutput else null,
        .state_changed = @import("native_settings.zig").stateChanged,
        .change_outputs = if (kms) @import("native_output_change.zig").fromClient else null,
        .outputs_presented = @import("native_output_change.zig").presented,
        .window_wait_changed = @import("native_settings.zig").windowWaitChanged,
        .frame_wait_submitted = if (@import("native_options").test_waits) @import("native_ipc.zig").frameSubmitted else null,
        .frame_wait_presented = if (@import("native_options").test_waits) @import("native_ipc.zig").framePresented else null,
        .wallpaper_modeset = if (@import("native_options").test_waits) @import("native_ipc.zig").wallpaperModeset else null,
        .step = Host.step,
        .paint = Host.paint,
        .motion = Host.motion,
        .button = Host.button,
        .keymap = Host.keymap,
        .modifiers = Host.modifiers,
        .repeat = Host.repeatInfo,
        .window_gap = Host.windowGap,
        .strip_preferences = Host.stripPreferences,
        .snap_to_edges = Host.snapToEdges,
        .allow_tearing = Host.allowTearing,
        .float_app = Host.floatApp,
        .float_choice = Host.floatChoice,
        .save_float_choice = Host.saveFloatChoice,
        .window_rules = Host.windowRules,
        .window_open_rules = Host.windowOpenRules,
        .shortcut = Host.shortcut,
        .switcher_modifiers = keyboard_input.switcherModifiers,
        .switcher_flow = Host.switcherFlow,
        .switcher_circle = Host.switcherCircle,
        .switcher_sample = Host.switcherSample,
        .switcher_navigation = keyboard_input.switcherNavigation,
        .move_modifier = keyboard_input.moveModifier,
        .switcher_hub = @import("taskbar/native_switcher_paint.zig").paintHub,
        .switcher_label = @import("taskbar/native_switcher_paint.zig").paintLabel,
        .switcher_paint = @import("taskbar/native_switcher_paint.zig").paint,
        .shell_shortcut = Host.shellShortcut,
        .super_tap = keyboard_input.superTap,
        .launch_shortcut = Host.launchShortcut,
        .ime_field = Host.imeField,
        .ime_clear = Host.imeClear,
        .ime_apply = Host.imeApply,
        .ime_offer = Host.imeOffer,
        .ime_key = Host.imeKey,
        .audio_key = Host.audioKey,
        .media_key = Host.mediaKey,
        .system_bell = @import("native_sounds.zig").systemBell,
        .device_changed = @import("native_sounds.zig").deviceChanged,
        .window_sound = @import("native_sounds.zig").windowChanged,
        .emoji_open = Host.emojiOpen,
        .capture_open = Host.captureOpen,
        .recording_toggle = Host.recordingToggle,
        .key = Host.key,
        .blur = Host.blur,
        .panel_step = Host.panelStep,
        .panel_visibility = Host.panelVisibility,
        .panel_paint = Host.panelPaint,
        .panel_paint_physical = Host.panelPaintPhysical,
        .window_grid_enabled = panel_callbacks.windowGridEnabled,
        .window_grid_motion = panel_callbacks.windowGridMotion,
        .show_window_menu = panel_callbacks.showWindowMenu,
        .xdg_window_menu = panel_callbacks.xdgWindowMenu,
        .dismiss_xdg_window_menu = panel_callbacks.dismissXdgWindowMenu,
        .menu_open = Host.menuOpen,
        .menu_visible = Host.menuVisible,
        .capture_picker_open = Host.capturePickerOpen,
        .capture_picker_head = Host.capturePickerHead,
        .menu_scrim = Host.menuScrim,
        .menu_tip_paint = Host.menuTipPaint,
        .menu_paint = Host.menuPaint,
        .menu_paint_physical = Host.menuPaintPhysical,
        .menu_overlay_paint = panel_callbacks.menuOverlayPaint,
        .menu_preview_cards = panel_callbacks.menuPreviewCards,
        .chip_preview_step = panel_callbacks.chipPreviewStep,
        .chip_preview_paint = panel_callbacks.chipPreviewPaint,
        .chip_preview_card = panel_callbacks.chipPreviewCard,
        .osd_step = Host.osdStep,
        .osd_paint = Host.osdPaint,
        .tooltip_step = Host.tooltipStep,
        .tooltip_paint = Host.tooltipPaint,
        .tooltip_visible = Host.tooltipVisible,
        .panel_motion = Host.panelMotion,
        .panel_button = Host.panelButton,
        .panel_scroll = Host.panelScroll,
        .panel_dragging = panel_callbacks.panelDragging,
        .panel_kinetic_target = panel_callbacks.panelKineticTarget,
        .panel_kinetic_scroll = panel_callbacks.panelKineticScroll,
        .bind = Host.bind,
        .attach = Host.attach,
        .unbind = Host.unbind,
    };
    if (kms and managed) return @intCast(native.run_kms(-1, if (supervised_card) |path| path.ptr else args[2], socket.ptr, &callbacks));
    if (kms and inherited) {
        const fd = std.fmt.parseInt(c_int, std.mem.span(args[2]), 10) catch return 2;
        return @intCast(native.run_kms(fd, null, args[3], &callbacks));
    }
    return @intCast(native.run_nested(if (parent) |display| display.ptr else args[1], socket.ptr, &callbacks));
}

pub export fn native_hdr_limits(data: [*]const u8, len: usize, limits: *native.struct_hdr_limits) bool {
    const caps = @import("output/edid_hdr.zig").hdr10(data[0..len]) orelse return false;
    if (caps.max_nits) |nits| limits.white = @min(limits.white, @as(f32, @floatCast(nits)));
    limits.peak = @intFromFloat(@round(caps.max_nits orelse 0));
    limits.minimum = @intFromFloat(@min(65535, @round((caps.min_nits orelse 0) * 10000)));
    limits.average = @intFromFloat(@round(caps.max_fall_nits orelse 0));
    return true;
}

test {
    _ = @import("ipc/native_server.zig");
    _ = @import("native_ipc.zig");
    _ = @import("native_menu_wait.zig");
    _ = @import("native_launch_receipt.zig");
    _ = @import("native_output_change.zig");
    _ = @import("native_config_reload.zig");
    _ = @import("pointer_change.zig");
    _ = @import("native_held_keys.zig");
    _ = @import("input/console_key.zig");
    _ = @import("input/start_tap.zig");
    _ = @import("native_kms_refusals.zig");
    _ = @import("output/last_display.zig");
    _ = @import("snap_model.zig");
    _ = @import("native_shortcut.zig");
    _ = @import("native_desktop_properties.zig");
    _ = SettingsPortal;
    _ = @import("native_shell_ime.zig");
    _ = @import("transfers/client_core.zig");
    _ = @import("taskbar/native_transfers.zig");
    _ = @import("taskbar/native_workspace_menu.zig");
    _ = @import("session/autostart_policy.zig");
    _ = @import("native_pointer_preference.zig");
    _ = @import("output/edid_name.zig");
    _ = @import("desktop/shortcut_launch.zig");
    _ = @import("desktop/watcher_commands.zig");
    _ = @import("tray_service.zig");
    _ = @import("taskbar/native_app_tray.zig");
    _ = @import("taskbar/native_start.zig");
    _ = @import("notifications/native_manager.zig");
    _ = @import("taskbar/native_notifications.zig");
    _ = @import("session/native_power_actions.zig");
    _ = @import("taskbar/native_power_menu.zig");
    _ = @import("taskbar/native_emoji.zig");
    _ = @import("taskbar/native_calendar.zig");
    _ = @import("audio/native_service.zig");
    _ = @import("volume_view.zig");
    _ = @import("taskbar/native_volume.zig");
    _ = @import("taskbar/native.zig");
    _ = @import("taskbar/native_settings.zig");
    _ = @import("native_cursor_theme.zig");
    _ = @import("capture/clipboard_grant.zig");
    _ = @import("screenshot/worker.zig");
    _ = @import("native_screenshot_host.zig");
    _ = @import("taskbar/native_capture_picker.zig");
    _ = @import("native_capture_preference.zig");
    _ = @import("capture/folder_history.zig");
    _ = @import("capture/recording_receipt.zig");
    _ = @import("native_recording.zig");
    _ = @import("taskbar/native_tooltip.zig");
    _ = @import("taskbar/native_chip_preview.zig");
    _ = @import("taskbar/preview_frame.zig");
    _ = @import("taskbar/preview_hover.zig");
    _ = @import("brightness.zig");
    _ = @import("native_kms_vrr.zig");
    _ = @import("taskbar/native_osd.zig");
    _ = @import("taskbar/native_switcher_paint.zig");
    _ = @import("session/native_battery.zig");
    _ = @import("power_profiles.zig");
    _ = @import("session/power_mode.zig");
    _ = @import("native_keyboard_group.zig");
    _ = @import("input_sources/native.zig");
    _ = @import("input_sources/model.zig");
    _ = @import("ipc/input_state.zig");
    _ = @import("taskbar/native_input_source.zig");
    _ = @import("network/native_host_test.zig");
    _ = @import("taskbar/native_network.zig");
    _ = @import("media/native_service.zig");
}

test "native brightness refuses a nested host before any backend call" {
    var host: Host = .{ .io = undefined, .env = undefined, .socket = "", .managed_seat = false };
    try std.testing.expect(!host.brightnessAllowed());
    host.brightness.adjust(&host, 1);
    try std.testing.expect(host.brightness.active == null);
    try std.testing.expect(host.brightness.pending == null);
    try std.testing.expect(host.brightness.reader == null);
    try std.testing.expect(host.brightness.child == null);
}

fn windowRuleFlags(rules: []const config.window_rules.WindowRule, identity: config.window_rules.WindowIdentity) u32 {
    const resolved = config.window_rules.resolve(rules, identity);
    var flags: u32 = if (resolved.always_on_top orelse false) native.DESKTOP_RULE_PINNED else 0;
    if (resolved.floating) |floating| flags |= if (floating) native.DESKTOP_RULE_FLOAT else native.DESKTOP_RULE_TILE;
    if (resolved.focus) |focus| flags |= if (focus) native.DESKTOP_RULE_FOCUS else native.DESKTOP_RULE_NO_FOCUS;
    return flags;
}

test "native window rules reuse browser PiP policy, allow user overrides and do not pin the main browser" {
    const t = std.testing;
    const id: config.window_rules.WindowIdentity = .{ .app_id = "org.mozilla.firefox", .title = "Picture-in-Picture" };
    try t.expectEqual(@as(u32, native.DESKTOP_RULE_PINNED | native.DESKTOP_RULE_FLOAT | native.DESKTOP_RULE_NO_FOCUS), windowRuleFlags(&.{}, id));
    try t.expectEqual(@as(u32, 0), windowRuleFlags(&.{}, .{ .app_id = id.app_id, .title = "Firefox" }));
    const override = [_]config.window_rules.WindowRule{.{ .app_id = &.{"org.mozilla.firefox"}, .always_on_top = false, .floating = false }};
    try t.expectEqual(@as(u32, native.DESKTOP_RULE_TILE | native.DESKTOP_RULE_NO_FOCUS), windowRuleFlags(&override, id));
}

fn notificationActivationToken(context: ?*anyopaque) ?[]const u8 {
    const self: *Host = @ptrCast(@alignCast(context orelse return null));
    if (!native.desktop_notification_activation_token(self.server, &self.transfer_token, self.transfer_token.len)) return null;
    return std.mem.sliceTo(&self.transfer_token, 0);
}

fn openRules(rules: []const config.window_rules.WindowRule, identity: config.window_rules.WindowIdentity) native.struct_window_open_rules {
    const ids = @import("session/settings_ids.zig");
    const wanted = config.window_rules.OpenRules.fromResolved(config.window_rules.resolve(rules, identity));
    const state = struct {
        fn of(value: ?bool) i8 {
            return if (value) |on| (if (on) 1 else -1) else 0;
        }
    }.of;
    var out: native.struct_window_open_rules = .{
        // Settings opens in the middle, unless a rule places it.
        .center = wanted.center orelse (std.mem.eql(u8, identity.app_id, ids.settings) or std.mem.eql(u8, identity.app_id, ids.welcome)),
        .has_x = wanted.x != null,
        .has_y = wanted.y != null,
        .x = wanted.x orelse 0,
        .y = wanted.y orelse 0,
        .width = wanted.width orelse 0,
        .height = wanted.height orelse 0,
        .maximized = state(wanted.maximized),
        .fullscreen = state(wanted.fullscreen),
    };
    // A longer name cannot be one of ours, so it counts as no output rule.
    if (wanted.getOutput()) |name| if (name.len < out.output.len) @memcpy(out.output[0..name.len], name);
    return out;
}

test "native window rules carry open-time position, size, output and state" {
    const t = std.testing;
    const rules = [_]config.window_rules.WindowRule{.{ .app_id = &.{"tool"}, .output = "DP-2", .x = -5, .width = 900, .maximized = false, .fullscreen = true }};
    const out = openRules(&rules, .{ .app_id = "tool", .title = "" });
    try t.expectEqualStrings("DP-2", std.mem.sliceTo(&out.output, 0));
    try t.expect(out.has_x and !out.has_y and !out.center and out.x == -5 and out.width == 900 and out.height == 0);
    try t.expect(out.maximized == -1 and out.fullscreen == 1);
    try t.expect(openRules(&.{}, .{ .app_id = "rediwm-settings", .title = "" }).center);
    const placed = [_]config.window_rules.WindowRule{.{ .app_id = &.{"rediwm-settings"}, .center = false }};
    try t.expect(!openRules(&placed, .{ .app_id = "rediwm-settings", .title = "" }).center);
}
