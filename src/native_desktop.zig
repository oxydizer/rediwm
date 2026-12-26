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
const desktop = @import("desktop/app.zig");
const watcher = @import("desktop/watcher.zig");
const desktop_host = @import("desktop/host.zig");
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

// Use the existing app-kit XKB, Compose and repeat handling. The desktop
// model also reads its modifiers during pointer dispatch.
const KeyTarget = struct {
    model: *desktop.App,
    bar: *Bar,
    host: *Host,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn handleKey(self: *KeyTarget, sym: u32, text: []const u8) void {
        if (self.bar.picker.open) {
            self.bar.picker.key(sym);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.emoji.open) {
            if (self.ctrl and !self.alt and sym == c.XKB_KEY_period) self.bar.emoji.dismiss() else self.bar.emoji.key(sym, if (self.alt or self.ctrl) "" else text, self.ctrl, self.shift);
            self.host.runEmojiSelection();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.settings.open) {
            self.bar.settings.key(sym, self.shift);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.volume.open) {
            self.bar.volume.key(sym, self.shift);
            self.bar.runMenuRequests();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.tray.open()) {
            self.bar.tray.authorize(native.desktop_hardware_active(self.host.server));
            self.bar.tray.key(sym);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.sources.open) {
            self.host.updateSourceAuthorization();
            self.bar.sources.key(sym, self.shift);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.network.open) {
            self.host.updateNetworkAuthorization();
            self.bar.network.key(sym, text, self.ctrl, self.shift, self.alt);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.battery.open) {
            self.host.updateNetworkAuthorization();
            self.bar.battery.key(sym, self.shift);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.calendar.open) {
            self.bar.calendar.key(sym);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.power_menu.open) {
            _ = self.bar.power_menu.key(sym, self.shift);
            self.host.runPowerSelection();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.workspace_menu.open) {
            self.bar.workspace_selection = self.bar.workspace_menu.key(sym, self.shift);
            self.host.runWorkspaceSelection();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.transfers.open) {
            if (self.bar.transfer_model) |model| self.bar.transfer_intent = self.bar.transfers.key(model, sym, self.shift);
            self.host.runTransferIntent();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.notices.open) {
            _ = self.bar.notices.key(sym, self.shift);
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (self.bar.start.open) {
            if (self.ctrl and !self.alt) switch (sym) {
                c.XKB_KEY_c, c.XKB_KEY_C => return self.host.copyStart(false),
                c.XKB_KEY_x, c.XKB_KEY_X => return self.host.copyStart(true),
                c.XKB_KEY_v, c.XKB_KEY_V => return self.host.pasteStart(),
                else => {},
            };
            self.bar.start.key(self.model, sym, if (self.alt or self.ctrl) "" else text, self.ctrl, self.shift);
            self.bar.runMenuRequests();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        self.model.key(sym, text);
    }

    pub fn keyRepeats(self: *KeyTarget, sym: u32, text: []const u8) bool {
        if (self.bar.network.open) return self.bar.network.keyRepeats(sym, text, self.ctrl, self.alt);
        if (self.bar.picker.open or self.bar.notices.open or self.bar.power_menu.open or self.bar.emoji.open or self.bar.calendar.open or self.bar.volume.open or self.bar.battery.open or self.bar.sources.open or self.bar.tray.open() or self.bar.settings.open) return false;
        if (self.bar.start.open) return !self.ctrl and !self.alt and switch (sym) {
            c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => true,
            else => text.len > 0 and text[0] >= ' ' and text[0] != 127,
        };
        return self.model.keyRepeats(sym, text);
    }
};

const Keys = struct {
    app: *KeyTarget,
    locale: []const u8,
    xkb_context: ?*c.xkb_context = null,
    xkb_state: ?*c.xkb_state = null,
    compose: ui.compose.Compose = .{},
    key_repeat: ui.key_repeat.KeyRepeat = .{},

    const keyboard = kit.Keyboard(Keys);
    pub const deliverKey = keyboard.deliverKey;
    pub const appRepeats = keyboard.appRepeats;

    fn reset(self: *Keys) void {
        self.key_repeat.stop();
        self.compose.reset();
    }

    fn deinit(self: *Keys) void {
        if (self.xkb_state) |state| c.xkb_state_unref(state);
        if (self.xkb_context) |context| c.xkb_context_unref(context);
        self.compose.deinit();
        ui.compose.flushTable();
    }
};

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
    pub fn manual(_: *Host) void {}
    pub fn changed(host: *Host, _: backlight.Kind, request: backlight.Request, level: ?f32) void {
        if (level) |confirmed| {
            if (request == .steps and allowed(host)) host.osd.show(.{ .kind = .brightness, .level = confirmed }, ui.anim.nowMs());
        }
        if (request != .query and level == null and allowed(host)) {
            _ = host.notifications.postNotification(@import("i18n").tr("Power"), 0, "", @import("i18n").tr("Brightness could not be changed. Check backlight support and permissions."), "", &.{}, 1, false, true, 4000, "", null) catch return;
        }
        Host.notificationChanged(host);
    }
});

const TransferClient = @import("transfers/client_core.zig").For(Host, TransferHooks);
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
        self.bar.applyTransfers(model, client.connection_epoch);
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }
};

const Host = struct {
    bar: Bar = .{},
    notifications: @import("notifications/native_manager.zig").Manager = .{ .allocator = a, .locked = true },
    preferences: ?config.loader.Config = null,
    accel_profile: config.types.AccelProfile = .flat,
    accel_curve: config.types.AccelCurve = undefined,
    cursor_theme: ?ui.xcursor.Theme = null,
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
    managed_seat: bool,
    supervised_session: bool = false,
    autostart_gate: @import("session/autostart_policy.zig").Gate = .{},
    xserver: @import("native_xserver.zig") = .{},
    power: ?PowerLink = null,
    power_actions: ?NativePower = null,
    audio: @import("audio/native_service.zig") = .{},
    battery: @import("session/native_battery.zig") = .{},
    power_profiles: ?*@import("power_profiles.zig").Manager = null,
    battery_warning: @import("taskbar/battery.zig").Warning = .{},
    battery_warning_id: ?u32 = null,
    network: ?*@import("network/manager.zig").Manager = null,
    sources: @import("input_sources/native.zig") = .{},
    network_private: bool = false,
    network_last_available: bool = false,
    brightness: NativeBrightness = .{},
    osd: @import("taskbar/native_osd.zig") = .{},
    tooltip: @import("taskbar/native_tooltip.zig") = .{},
    media: @import("media/native_service.zig") = .{},
    screenshot: @import("native_screenshot_host.zig").Manager = .{},
    recording: @import("native_recording.zig") = .{},
    capture_disk: ?*@import("config_runtime/disk_lane.zig").For(Host) = null,
    capture_save_pending: bool = false,
    capture_save_override: ?bool = null,
    pointer_override: ?@import("native_pointer_preference.zig").Snapshot = null,
    pointer_pref_pending: bool = false,
    pointer_refresh_pending: bool = false,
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

    fn from(context: ?*anyopaque) *Host {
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

    fn propertiesExecutor(context: ?*anyopaque) anyerror!*@import("desktop/properties_executor.zig").Executor {
        const self = from(context);
        const app = if (self.app) |*value| value else return error.Unavailable;
        return self.properties.ensure(self.io, self.loop, .{ .app = app, .context = self, .changed = propertiesChanged });
    }

    fn propertiesChanged(context: *anyopaque) void {
        const self = from(context);
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }

    fn newest(context: ?*anyopaque) u64 {
        return native.desktop_newest_window(from(context).server);
    }

    fn appeared(context: ?*anyopaque, pid: i32, app_id: []const u8, after: u64) bool {
        return native.desktop_window_appeared(from(context).server, pid, app_id.ptr, app_id.len, after);
    }

    fn bottom(context: ?*anyopaque) ?i32 {
        const bar = &from(context).bar;
        return bar.output.height - bar.work.y - bar.work.height;
    }

    fn notificationChanged(context: ?*anyopaque) void {
        const self = from(context);
        self.bar.dirty = true;
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }

    fn notify(context: ?*anyopaque, message: []const u8) void {
        const self = from(context);
        _ = self.notifications.postNotification("RediWM", 0, "", @import("i18n").tr("Desktop"), message, &.{}, 1, false, false, -1, "rediwm", null) catch |err| {
            std.log.warn("desktop notification: {t}: {s}", .{ err, message });
        };
    }

    fn publishSelection(context: ?*anyopaque, paths: []const []const u8, cut: bool) void {
        const self = from(context);
        if (paths.len == 0) return native.desktop_clipboard_clear_owned(self.server);
        const uris = @import("desktop/dnd.zig").uriList(a, paths) catch return;
        defer a.free(uris);
        if (!native.desktop_clipboard_files(self.server, uris.ptr, uris.len, cut))
            std.log.warn("native desktop clipboard: could not publish file selection", .{});
    }

    fn pasteFiles(context: ?*anyopaque, dir: []const u8) desktop_host.Paste {
        const self = from(context);
        if (self.file_paste_pending) return .ignored;
        const fd = native.desktop_clipboard_paste_files(self.server);
        if (fd == -2) return .local;
        if (fd < 0) return .ignored;
        const app = &self.app.?;
        app.worker.drop_done.store(false, .release);
        app.worker.enqueue(.{ .kind = .drop, .path = dir, .value = "paste", .fd = fd, .file_cell = app.geometry.snap(app.x, app.y) });
        self.file_paste_pending = true;
        return .transfer;
    }

    fn copyText(context: ?*anyopaque, bytes: []const u8) bool {
        const self = from(context);
        const published = native.desktop_clipboard_text(self.server, bytes.ptr, bytes.len);
        if (!published) std.log.warn("native desktop clipboard: could not publish text selection", .{});
        return published;
    }

    fn pasteText(context: ?*anyopaque) void {
        const self = from(context);
        self.text_paste.cancel();
        const app = &self.app.?;
        if (app.notes.focus == null or app.notes.items.items.len == 0 or self.bar.start.open) return;
        const fd = native.desktop_clipboard_paste_text(self.server);
        if (fd < 0) return;
        self.text_paste_note = app.notes.front().id;
        self.text_paste_target = .note;
        _ = self.text_paste.attach(self.loop, a, fd, @import("clipboard_pipe.zig").max_text_bytes, false, 5000, *Host, pasted, self);
    }

    fn pasted(self: *Host, bytes: []const u8) void {
        const app = if (self.app) |*value| value else return;
        if (!native.desktop_clipboard_text_access(self.server)) return;
        if (self.text_paste_target == .start) {
            if (!self.bar.start.open or !self.bar.start.insertPasted(app, bytes)) return;
            self.bar.layoutMenu();
            self.bar.dirty = true;
            watcher.Worker.signal(app.worker.wake_main);
            return;
        }
        if (self.bar.start.open or app.notes.focus == null or app.notes.items.items.len == 0 or
            app.notes.front().id != self.text_paste_note or app.menu or app.edit != .none) return;
        @import("desktop/note_input.zig").pasted(app, bytes);
        app.invalidate();
        watcher.Worker.signal(app.worker.wake_main);
    }

    fn copyStart(self: *Host, cut: bool) void {
        const bytes = self.bar.start.selectedText();
        if (bytes.len == 0 or !copyText(self, bytes)) return;
        if (cut) {
            self.bar.start.cutSelected(&self.app.?);
            self.bar.layoutMenu();
            self.bar.dirty = true;
        }
    }

    fn pasteStart(self: *Host) void {
        self.text_paste.cancel();
        const fd = native.desktop_clipboard_paste_text(self.server);
        if (fd < 0) return;
        self.text_paste_target = .start;
        _ = self.text_paste.attach(self.loop, a, fd, 4096, false, 5000, *Host, pasted, self);
    }

    fn cancelPaste(context: ?*anyopaque) void {
        from(context).text_paste.cancel();
    }

    fn launchAccepted(context: ?*anyopaque, token: u64) void {
        const self = from(context);
        if (self.bar.start.launchAccepted(token)) {
            self.bar.layoutMenu();
            self.bar.dirty = true;
        }
    }

    fn clipboardRetire(context: ?*anyopaque) callconv(.c) void {
        native.desktop_clipboard_clear_owned(from(context).server);
    }

    fn clipboardSend(context: ?*anyopaque, bytes: [*c]const u8, len: usize, fd: c_int) callconv(.c) void {
        const self = from(context);
        if (self.app != null) {
            _ = self.clipboard_writers.start(self.loop, a, fd, bytes[0..len], 10_000);
        } else _ = std.c.close(fd);
    }

    fn loadPreferences(self: *Host) ?config.loader.Config {
        const path = config.path.resolvePath(self.env, a) catch return null;
        defer a.free(path);
        std.Io.Dir.cwd().access(self.io, path, .{}) catch return null;
        return config.loader.load(path, a, self.io, self.env) catch null;
    }

    fn x11Settings(context: ?*anyopaque, highest: u32, result: [*c]native.struct_x11_settings) callconv(.c) void {
        const prefs = if (from(context).preferences) |*value| value else return;
        const config_x = &prefs.compositor;
        if (!config_x.xwayland_native_scaling and config_x.xwayland_scale == 0) return;
        const scale = @import("xwayland_scale.zig");
        result.*.scale = scale.renderFactor(config_x.xwayland_scale, config_x.xwayland_native_scaling, @as(f64, @floatFromInt(highest)) / 120);
        const theme = @import("cursor_theme.zig").managerTheme(prefs.input.cursor_theme);
        const hints = scale.resourceManager(&result.*.resources, result.*.scale, theme) catch return;
        result.*.length = hints.len;
    }

    fn startX11(context: ?*anyopaque, sockets: [*c]c_int) callconv(.c) bool {
        const self = from(context);
        self.xserver.start(self.app.?.worker, self.loop, self.io, sockets) catch |err| {
            std.log.err("starting Xwayland: {t}", .{err});
            return false;
        };
        return true;
    }

    fn x11Display(context: ?*anyopaque, number: [*c]const u8) callconv(.c) bool {
        const self = from(context);
        self.xserver.publish(self.app.?.worker, number) catch |err| {
            std.log.err("updating Xwayland display: {t}", .{err});
            return false;
        };
        return true;
    }

    fn sessionReady(context: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        var map = self.app.?.worker.cloneChildEnv() catch return false;
        defer map.deinit();
        self.readiness.start(a, self.io, self.env, &map, self.loop, self, acknowledged, .native) catch return false;
        return true;
    }

    fn acknowledged(context: *anyopaque, result: session_activation.Readiness.Failure!void) void {
        const self = from(context);
        result catch return native.desktop_session_failed(self.server);
        std.log.info("native session ready on {s}", .{self.socket});
        self.launchSessionClients();
        if (self.benchmark_fd) |fd| {
            self.benchmark_source = self.loop.addFd(*Host, fd, .{ .readable = true }, benchmarkFd, self) catch blk: {
                self.closeBenchmark();
                break :blk null;
            };
        }
    }

    // Fixed, private benchmark IPC. The harness creates the connected socket
    // before launch; there is no bind/listen endpoint in the user's session.
    fn closeBenchmark(self: *Host) void {
        if (self.benchmark_source) |source| source.remove();
        self.benchmark_source = null;
        if (self.benchmark_fd) |fd| _ = std.c.close(fd);
        self.benchmark_fd = null;
        if (self.benchmark_drag_id != 0) {
            var box: native.struct_desktop_capture_window = undefined;
            _ = native.desktop_benchmark_drag(self.server, &self.benchmark_drag_id, 3, 0, 0, 0, &box);
            self.benchmark_drag_id = 0;
        }
        if (self.benchmark_recording) self.recording.stop();
        self.benchmark_recording = false;
    }

    fn benchmarkReply(self: *Host, command: []const u8, response: []u8) []const u8 {
        if (self.verifiedLogin() or !self.screenshot.active()) return "blocked";
        if (std.mem.eql(u8, command, "info")) {
            var map = self.app.?.worker.cloneChildEnv() catch return "unavailable";
            defer map.deinit();
            const display = map.get("DISPLAY") orelse return "unavailable";
            const authority = map.get("XAUTHORITY") orelse return "unavailable";
            var outputs: [2]@import("native_screenshot_host.zig").Output = undefined;
            if (self.screenshot.outputs(&outputs) != 1) return "unsupported-output-count";
            return std.fmt.bufPrint(response, "ok\n{s}\n{s}\n{d} {d}\n{d}", .{ display, authority, outputs[0].width, outputs[0].height, std.c.getpid() }) catch "unavailable";
        }
        if (std.mem.startsWith(u8, command, "idle-")) {
            var sample: native.struct_desktop_idle_sample = undefined;
            if (self.recording.status() != .idle or !native.desktop_benchmark_idle(self.server, &sample)) return "unavailable";
            if (std.mem.eql(u8, command, "idle-open-calendar")) {
                if (self.bar.menuOpen() or self.app == null) return "busy";
                self.bar.calendar.show();
                self.bar.layoutMenu();
                notificationChanged(self);
                return "ok";
            }
            if (std.mem.eql(u8, command, "idle-close-calendar")) {
                if (!self.bar.calendar.open) return "not-open";
                self.bar.dismiss();
                notificationChanged(self);
                return "ok";
            }
            if (!std.mem.eql(u8, command, "idle-sample")) return "unknown-command";
            const menu: u32 = if (self.bar.calendar.open) 1 else if (self.bar.menuOpen()) 2 else 0;
            return std.fmt.bufPrint(response,
                "ok {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}",
                .{ sample.repaints, sample.renders, sample.damaged, sample.shell_updates, sample.shell_changes,
                   sample.shell_timers, sample.shell_workers, sample.shell_idles, sample.short_arms,
                   sample.publishes, sample.requests, sample.attempts, sample.kept, sample.modesets, sample.failed,
                   sample.queued, sample.completed, sample.layout_revision, sample.pending, menu, std.c.getpid() }) catch "unavailable";
        }
        if (std.mem.startsWith(u8, command, "resize-")) {
            const scene_info = std.mem.eql(u8, command, "resize-info") and
                std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1") and
                (std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_GPU_TIMING") orelse "", "1") or
                std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_OVERLAY_BACKGROUND_PROOF") orelse "", "1"));
            if (!scene_info and !std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_RESIZE_BENCH") orelse "", "1")) return "blocked";
            if (std.mem.eql(u8, command, "resize-info")) {
                var outputs: [2]@import("native_screenshot_host.zig").Output = undefined;
                if (self.screenshot.outputs(&outputs) != 1) return "unsupported-output-count";
                return std.fmt.bufPrint(response, "ok\n{s}\n{d} {d}\n{d}", .{ self.socket, outputs[0].width, outputs[0].height, std.c.getpid() }) catch "unavailable";
            }
            const query = std.mem.eql(u8, command, "resize-window");
            const end_grab = std.mem.eql(u8, command, "resize-end");
            const begin_grab = std.mem.eql(u8, command, "resize-begin");
            const resize_step = std.mem.startsWith(u8, command, "resize-step ");
            if (!query and !end_grab and !begin_grab and !resize_step) return "invalid";
            var width: c_int = 320;
            var height: c_int = 240;
            if (resize_step) {
                var fields = std.mem.splitScalar(u8, command[12..], ' ');
                width = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                height = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                if (fields.next() != null) return "invalid";
            }
            const action: c_uint = if (query) 0 else if (begin_grab) 1 else if (resize_step) 2 else 3;
            var box: native.struct_desktop_capture_window = undefined;
            if (!native.desktop_benchmark_resize(self.server, &self.benchmark_drag_id, action, width, height, &box)) return "unavailable";
            if (end_grab) return "ok";
            return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
        }
        if (std.mem.startsWith(u8, command, "drag-")) {
            if (!std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1")) return "blocked";
            const query = std.mem.eql(u8, command, "drag-window");
            const end_grab = std.mem.eql(u8, command, "drag-end");
            const begin_grab = std.mem.startsWith(u8, command, "drag-begin ");
            const move_grab = std.mem.startsWith(u8, command, "drag-move ");
            if (!query and !end_grab and !begin_grab and !move_grab) return "invalid";
            var x: c_int = 0;
            var y: c_int = 0;
            var request_ns: u64 = 0;
            if (begin_grab or move_grab) {
                const coordinate_offset: usize = if (begin_grab) 11 else 10;
                var fields = std.mem.splitScalar(u8, command[coordinate_offset..], ' ');
                x = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                y = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                if (move_grab) request_ns = std.fmt.parseInt(u64, fields.next() orelse return "invalid", 10) catch return "invalid";
                if (fields.next() != null) return "invalid";
            }
            const action: c_uint = if (query) 0 else if (begin_grab) 1 else if (move_grab) 2 else 3;
            var box: native.struct_desktop_capture_window = undefined;
            if (!native.desktop_benchmark_drag(self.server, &self.benchmark_drag_id, action, request_ns, x, y, &box)) return "unavailable";
            if (end_grab) return "ok";
            return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
        }
        if (std.mem.eql(u8, command, "window") or std.mem.startsWith(u8, command, "move ") or std.mem.startsWith(u8, command, "measure-move ")) {
            const move = !std.mem.eql(u8, command, "window");
            const measure = std.mem.startsWith(u8, command, "measure-move ");
            var request_ns: u64 = 0;
            var x: c_int = 0;
            var y: c_int = 0;
            if (move) {
                const coordinate_offset: usize = if (measure) 13 else 5;
                var fields = std.mem.splitScalar(u8, command[coordinate_offset..], ' ');
                x = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                y = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
                if (measure) request_ns = std.fmt.parseInt(u64, fields.next() orelse return "invalid", 10) catch return "invalid";
                if (fields.next() != null) return "invalid";
            }
            var box: native.struct_desktop_capture_window = undefined;
            if (!native.desktop_benchmark_glx(self.server, move, measure, request_ns, x, y, &box)) return "unavailable";
            return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
        }
        if (std.mem.eql(u8, command, "record-start")) {
            if (self.recording.status() != .idle or self.benchmark_recording) return "busy";
            const output = self.screenshot.currentOutput(0) orelse return "unavailable";
            self.queueRecording(.{ .output = output }) catch return "unavailable";
            self.benchmark_recording = true;
            return "ok";
        }
        if (std.mem.eql(u8, command, "record-stop")) {
            if (!self.benchmark_recording or self.recording.status() != .recording) return "not-recording";
            self.recording.stop();
            self.benchmark_recording = false;
            return "ok";
        }
        if (std.mem.eql(u8, command, "record-status")) {
            // The manager has spawned the child before its Wayland capture
            // session exists. Do not start the timed phase on mere spawn.
            const status = self.recording.status();
            const state = if (status == .recording and !native.desktop_capturing(self.server)) "starting" else @tagName(status);
            return std.fmt.bufPrint(response, "{s} {d}", .{ state, self.recording.receipt_generation }) catch "unavailable";
        }
        return "unknown-command";
    }

    fn benchmarkFd(fd: c_int, _: wl.EventMask, self: *Host) c_int {
        var command: [64]u8 = undefined;
        const got = std.posix.system.recv(fd, &command, command.len, std.posix.MSG.DONTWAIT | std.posix.MSG.TRUNC);
        if (got < 0 and std.posix.errno(got) == .AGAIN) return 0;
        if (got <= 0 or got > command.len) {
            self.closeBenchmark();
            return 0;
        }
        var response: [4096]u8 = undefined;
        const reply = self.benchmarkReply(command[0..@intCast(got)], &response);
        if (std.posix.system.send(fd, reply.ptr, reply.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL) != reply.len) self.closeBenchmark();
        return 0;
    }

    fn launchSessionClients(self: *Host) void {
        const app = if (self.app) |*value| value else return;
        // The first physical frame and supervisor acknowledgment are already
        // established. Enqueue work on the desktop worker, never run a
        // configured shell or read disk on the compositor dispatch thread.
        const policy = @import("session/autostart_policy.zig");
        const prefs = if (self.preferences) |*value| value else null;
        policy.dispatch(&self.autostart_gate, self.verifiedLogin(), true, if (prefs) |value| value.autostart else &.{}, if (prefs) |value| value.notifications.daemon else "", config.loader.isDesktopClient, app.worker, enqueueAutostart);
    }

    fn enqueueAutostart(context: *anyopaque, kind: @import("session/autostart_policy.zig").Launch, command: []const u8) void {
        const worker: *watcher.Worker = @ptrCast(@alignCast(context));
        if (!worker.launchShortcut(if (kind == .restore_alarms) .restore_alarms else .shell, command, 0))
            std.log.warn("could not queue native session client", .{});
    }

    fn announceLock(context: ?*anyopaque, locked: bool) callconv(.c) void {
        const self = from(context);
        if (locked) {
            self.closeBenchmark();
            self.screenshot.retire();
            self.recording.retire();
            self.text_paste.cancel();
            self.clipboard_writers.cancel();
            self.bar.dismiss();
            self.osd.cancel();
            self.notifications.setPresentation(true, false, false);
        }
        if (self.supervised_session) session_activation.reportLocked(self.env, locked);
        if (self.power) |*power| power.lockChanged(locked);
    }

    fn wantsInhibitor(context: *anyopaque, which: PowerLink.Inhibitor) bool {
        if (which != .sleep) return false;
        return if (from(context).preferences) |*prefs| prefs.compositor.lock_on_suspend else true;
    }

    fn lockForSleep(context: *anyopaque) bool {
        return native.desktop_lock_pending(from(context).server);
    }

    fn scheduleCover(context: *anyopaque) void {
        native.desktop_request_cover(from(context).server);
    }

    fn powerInspect(context: *anyopaque, conn: *@import("dbus").Connection) void {
        if (from(context).power_actions) |*actions| actions.inspect(conn);
    }

    fn powerReset(context: *anyopaque) void {
        if (from(context).power_actions) |*actions| actions.reset();
    }

    fn powerUnavailable(context: *anyopaque, err: @import("dbus").Connection.Failure) void {
        if (from(context).power_actions) |*actions| actions.unavailable(err);
    }

    fn powerSessionResolved(context: *anyopaque) void {
        from(context).brightness.sessionResolved();
        powerChanged(context);
    }

    fn powerChanged(context: *anyopaque) void {
        notificationChanged(context);
    }

    fn powerFailure(context: *anyopaque, title: []const u8, why: []const u8) void {
        const self = from(context);
        _ = self.notifications.postNotification(@import("i18n").tr("Power"), 0, "", title, why, &.{}, 1, false, true, 4000, "", null) catch {};
    }

    fn lockCovered(context: ?*anyopaque) callconv(.c) void {
        if (from(context).power) |*power| power.lockCovered();
    }

    fn allowGlobal(context: ?*anyopaque, engine: [*c]const u8, app: [*c]const u8, name: [*c]const u8) callconv(.c) bool {
        const policy = @import("global_filter.zig");
        const allowed = if (from(context).preferences) |*prefs|
            prefs.sandboxAllowGroups(if (app != null) std.mem.span(app) else null, if (engine != null) std.mem.span(engine) else null)
        else
            policy.GroupSet.empty;
        return policy.pureFilterDecision(null, true, allowed, std.mem.span(name));
    }

    fn monitor(self: *Host, name: [*c]const u8) ?config.loader.OutputConfig {
        const prefs = if (self.preferences) |*value| value else return null;
        for (prefs.outputs) |output| {
            if (std.mem.eql(u8, output.name, std.mem.span(name))) return output;
        }
        return null;
    }

    fn monitorSettings(context: ?*anyopaque, name: [*c]const u8, result: [*c]native.struct_monitor_settings) callconv(.c) void {
        const output = from(context).monitor(name) orelse config.loader.OutputConfig{};
        result.* = .{
            .width = output.width orelse 0,
            .height = output.height orelse 0,
            .refresh_mhz = output.refresh_mhz orelse 0,
            .hdr_white = if (output.hdr == .on) output.sdr_white else 0,
            .primary = output.primary,
            .transform = switch (output.transform) {
                inline else => |value| @intCast(@backingInt(@field(wl.Output.Transform, @tagName(value)))),
            },
            .positioned = output.x != null or output.y != null,
            .x = output.x orelse 0,
            .y = output.y orelse 0,
            .enabled = output.enabled,
        };
    }

    fn outputScale(context: ?*anyopaque, name: [*c]const u8, width: c_int, height: c_int, width_mm: c_int, height_mm: c_int) callconv(.c) u32 {
        const output = from(context).monitor(name) orelse config.loader.OutputConfig{};
        const scale = output.scale orelse @import("output_scale.zig").calculate(width, height, width_mm, height_mm);
        return @intFromFloat(@round(std.math.clamp(scale, 1, 3) * 120));
    }

    fn inputSettings(context: ?*anyopaque, result: [*c]native.struct_input_settings) callconv(.c) bool {
        const self = from(context);
        const input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
        self.accel_profile = input.accel_profile;
        self.accel_curve = config.types.AccelCurve.init(input.accel_p1, input.accel_p2, input.accel_max_speed);
        const map = if (self.preferences) |*prefs| prefs.keyboard_keymap else null;
        const keyboard_map: *c.xkb_keymap = if (map) |loaded|
            c.xkb_keymap_ref(@ptrCast(loaded)) orelse return false
        else
            @ptrCast(config.keymap.compile(a, input) catch return false);
        if (self.cursor_theme == null) {
            var options = ui.xcursor.Theme.Options.environment();
            options.name = input.cursor_theme;
            options.size = input.cursor_size;
            self.cursor_theme = ui.xcursor.Theme.init(a, options) catch null;
        }
        const arrow = if (self.cursor_theme) |*theme| theme.get("default") orelse ui.client_cursor.arrow else ui.client_cursor.arrow;
        const frame = arrow.frames[0];
        result.* = .{
            .keymap = @ptrCast(keyboard_map),
            .rate = @intCast(input.key_repeat_rate),
            .delay = @intCast(input.key_repeat_delay),
            .arrow = frame.pixels.ptr,
            .width = @intCast(frame.width),
            .height = @intCast(frame.height),
            .hotspot_x = @intCast(frame.hotspot_x),
            .hotspot_y = @intCast(frame.hotspot_y),
        };
        return true;
    }

    fn pointerInfo(_: ?*anyopaque, device: ?*anyopaque, result: [*c]native.struct_pointer_info) callconv(.c) void {
        result.* = std.mem.zeroes(native.struct_pointer_info);
        if (comptime @import("native_options").kms) {
            const libinput = @import("c_libinput");
            const backend = @import("libinput_identity.zig");
            const identity = @import("pointer_identity.zig");
            const handle: *libinput.libinput_device = @ptrCast(device orelse return);
            result.*.touchpad = backend.kind(handle) == .touchpad;
            const stable_id = backend.get(handle, identity.pointer_prefix) orelse return;
            const text = stable_id.text();
            if (text.len >= result.*.id.len) return;
            @memcpy(result.*.id[0..text.len], text);
        }
    }

    fn pointerSettings(context: ?*anyopaque, id: [*c]const u8, touchpad: bool, result: [*c]native.struct_pointer_settings) callconv(.c) void {
        const self = from(context);
        const input = self.pointerInput();
        const records: []const config.input_device.Record = if (self.preferences) |*prefs| prefs.input_devices else &.{};
        const effective = config.input_device.resolve(input, records, if (id == null) null else std.mem.span(id), touchpad);
        result.* = .{
            .speed = effective.pointer_speed,
            .natural_scroll = effective.natural_scroll,
            .left_handed = effective.left_handed,
            .tap = effective.tap_to_click,
            .tap_drag = effective.tap_drag,
            .click_lock = effective.click_lock,
            .tap_map = switch (effective.tap_button_map) {
                .device_default => native.DESKTOP_TAP_MAP_DEFAULT,
                .lrm => native.DESKTOP_TAP_MAP_LRM,
                .lmr => native.DESKTOP_TAP_MAP_LMR,
                .lrn => native.DESKTOP_TAP_MAP_LRN,
            },
            .tap_drag_fingers = switch (effective.tap_drag_fingers) {
                .device_default => native.DESKTOP_TAP_DRAG_DEFAULT,
                .single => native.DESKTOP_TAP_DRAG_SINGLE,
                .single_two => native.DESKTOP_TAP_DRAG_SINGLE_TWO,
                .single_two_three => native.DESKTOP_TAP_DRAG_SINGLE_TWO_THREE,
            },
            .disable_while_typing = effective.disable_while_typing,
            .strict_disable_while_typing = touchpad and input.strict_disable_while_typing,
        };
    }

    fn pointerMultiplier(context: ?*anyopaque, dx: f64, dy: f64) callconv(.c) f64 {
        const self = from(context);
        return self.accel_curve.multiplier(self.accel_profile, dx, dy);
    }

    fn touchInfo(_: ?*anyopaque, device: ?*anyopaque, result: [*c]native.struct_touch_info) callconv(.c) void {
        result.* = std.mem.zeroes(native.struct_touch_info);
        if (comptime @import("native_options").kms) {
            const libinput = @import("c_libinput");
            const backend = @import("libinput_identity.zig");
            const identity = @import("pointer_identity.zig");
            const handle: *libinput.libinput_device = @ptrCast(device orelse return);
            if (libinput.libinput_device_get_output_name(handle)) |name| {
                const text = std.mem.span(name);
                result.*.reported = text.len != 0;
                if (text.len < result.*.reported_output.len) @memcpy(result.*.reported_output[0..text.len], text);
            }
            const stable_id = backend.get(handle, identity.touch_prefix) orelse return;
            const text = stable_id.text();
            if (text.len < result.*.id.len) @memcpy(result.*.id[0..text.len], text);
        }
    }

    fn touchOutput(context: ?*anyopaque, id: [*c]const u8, name: [*c]u8, capacity: usize) callconv(.c) bool {
        const prefs = if (from(context).preferences) |*settings_config| settings_config else return false;
        const wanted = config.input_device.findOutput(prefs.input_devices, if (id == null) return false else std.mem.span(id)) orelse return false;
        // A configured name that cannot fit a DRM connector name must not
        // silently become an automatic mapping.
        if (capacity != 0) name[0] = 0;
        if (wanted.len < capacity) {
            @memcpy(name[0..wanted.len], wanted);
            name[wanted.len] = 0;
        }
        return true;
    }

    fn startIcons(self: *Host) !void {
        var cfg = try @import("icon_theme.zig").resolveConfig(self.icon_arena.allocator(), self.env);
        if (self.preferences) |*prefs| {
            if (prefs.compositor.icon_theme.len != 0) cfg.theme_name = prefs.compositor.icon_theme;
            if (prefs.theme_pack) |pack| {
                cfg.override_root = pack.root;
                if (pack.icon_theme.len != 0) cfg.theme_name = pack.icon_theme;
            }
        }
        const service = try @import("icon_service.zig").IconService.create(a, cfg, self.io);
        errdefer service.deinit();
        self.icon_wake = try self.loop.addFd(*Host, service.wakeFd(), .{ .readable = true }, iconReady, self);
        self.icon_service = service;
        self.bar.attachIcons(service);
    }

    fn iconReady(_: c_int, _: wl.EventMask, self: *Host) c_int {
        const service = self.icon_service orelse return 0;
        service.drainCompletions();
        self.bar.dirty = true;
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
        return 0;
    }

    fn stopIcons(self: *Host) void {
        if (self.icon_wake) |source| source.remove();
        self.icon_wake = null;
        if (self.icon_service) |service| service.deinit();
        self.icon_service = null;
        self.icon_arena.deinit();
    }

    fn init(self: *Host) !void {
        @import("i18n").init(self.env, &@import("ui").text.canDraw);
        self.screenshot.port = .{ .server = self.server, .loop = self.loop, .io = self.io, .env = self.env, .context = self, .changed = captureChanged, .report = captureReport };
        self.recording.port = .{ .server = self.server, .loop = self.loop, .io = self.io, .env = self.env, .context = self, .history = &self.screenshot.history, .changed = captureChanged, .report = recordingReport, .scope = recordingScope };
        settings.loadTheme(a, self.io, self.env);
        if (auth_enabled) self.guard = try Guard.create(self.server, self.loop, ui.compose.localeFromEnviron(self.env));
        errdefer if (auth_enabled) self.guard.?.destroy();
        self.bar.init(self.io, self.env, if (self.preferences) |*prefs| prefs else null);
        // Private physical A/B only; the normal native desktop uses a
        // static charging icon and has no decoration-only deadline.
        self.bar.configureBatteryDiagnostic(self.env.getPosix("REDIWM_NATIVE_BATTERY_DIAGNOSTIC"), self.managed_seat and self.supervised_session,
            std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1"),
            std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_ORIGIN_PROBE") orelse "", "1"));
        self.bar.capture_history = &self.screenshot.history;
        self.bar.recording = &self.recording;
        self.bar.power_menu.allow_lock = auth_enabled;
        errdefer self.bar.deinit();
        self.startIcons() catch |err| std.log.warn("native icon service unavailable: {t}", .{err});
        errdefer self.stopIcons();
        if (@import("session/launch_policy.zig").isTruthy(self.env.getPosix("REDIWM_APP_SCOPES")))
            self.app_scopes = try scopes.Scopes.create(a, self.loop, self.env);
        errdefer if (self.app_scopes) |scope| scope.destroy();
        var child_env = try self.env.createMap(a);
        errdefer child_env.deinit();
        try @import("child_env.zig").apply(&child_env, .{
            .wayland_display = self.socket,
            .input_method = if (self.managed_seat) if (self.preferences) |*prefs| prefs.input_method.env else .none else .none,
            .app_scopes = self.app_scopes != null,
        });
        _ = child_env.swapRemove("REDIWM_SOCKET");
        _ = child_env.swapRemove("REDIWM_NATIVE_BENCH_FD");
        _ = child_env.swapRemove("REDIWM_NATIVE_BENCH_PID");
        @import("session/native_launch.zig").clearSelectors(&child_env);
        const worker = try watcher.Worker.init(self.io, self.env, child_env);
        if (self.icon_service) |service| worker.updateTheme(service.cfg);
        self.app = .{ .worker = worker, .host = .{ .ctx = self, .vtable = &vtable } };
        if (self.bar.sections.shown(.transfers)) {
            self.transfer_client = TransferClient.create(self) catch |err| blk: {
                std.log.warn("native Transfers subscriber unavailable: {t}", .{err});
                break :blk null;
            };
            if (self.transfer_client) |client| self.bar.applyTransfers(&client.model, client.connection_epoch);
        }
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
        if (self.preferences) |*prefs| self.battery_warning.threshold = prefs.power.low_battery_percent;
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
        self.bar.settings.service = &self.audio;
        self.bar.settings.brightness = .{ .context = self, .read = settingsBrightness, .query = querySettingsBrightness, .set = setSettingsBrightness };
        self.bar.settings.pointer_port = .{ .context = self, .read = settingsPointer, .set = setSettingsPointer };
        self.bar.volume.media_service = &self.media;
        self.audio.context = self;
        self.audio.changed = audioChanged;
        self.audio.start(a, self.loop, self.env, self.managed_seat, self.verifiedLogin()) catch |err|
            std.log.warn("native audio unavailable: {t}", .{err});
        self.media.context = self;
        self.media.changed = mediaChanged;
        self.media.start(a, self.loop, self.env, self.managed_seat) catch |err|
            std.log.warn("native media unavailable: {t}", .{err});
        // Only an authenticated, seat-managed backend participates in
        // system sleep. Never claim inhibitors from a nested desktop.
        if (auth_enabled and self.managed_seat) {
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
            };
            self.power_actions = .{
                .allocator = a,
                .io = self.io,
                .link = &self.power.?,
                .context = self,
                .report_failure = powerFailure,
                .changed = powerChanged,
                .managed_login = self.verifiedLogin(),
            };
            self.bar.power_menu.service = &self.power_actions.?;
            _ = self.power.?.connection() catch |err| {
                std.log.warn("native login manager unavailable: {t}", .{err});
            };
        }
    }

    fn start(context: ?*anyopaque, loop: ?*anyopaque, server: ?*anyopaque) callconv(.c) c_int {
        const self = from(context);
        self.server = server.?;
        self.loop = @ptrCast(@alignCast(loop.?));
        self.init() catch |err| {
            std.log.err("starting native desktop: {s}", .{@errorName(err)});
            return -1;
        };
        if (self.preferences) |*prefs| {
            // Native automatic split layout is available; scrolling and
            // canvas remain separate, not aliases for a different policy.
            native.desktop_layout_set(self.server, prefs.compositor.desktop_mode == .tiling);
            if (prefs.compositor.desktop_mode == .scrolling) prefs.compositor.desktop_mode = .classic;
        }
        return self.app.?.worker.wake_main;
    }

    fn step(context: ?*anyopaque, width: c_int, height: c_int, wake: bool, delay: [*c]c_int) callconv(.c) bool {
        const self = from(context);
        const app = &self.app.?;
        self.screenshot.retireIdle();
        if (self.pointer_refresh_pending and native.desktop_refresh_pointer_settings(self.server)) {
            self.pointer_refresh_pending = false;
            notificationChanged(self);
        }
        if (wake) {
            watcher.Worker.drain(app.worker.wake_main);
            desktop_host.takeChildren(app.worker, self, self.loop);
            if (self.file_paste_pending and app.worker.drop_done.load(.acquire))
                self.file_paste_pending = false;
        }
        Keys.keyboard.repeatDue(&self.keys);
        if (app.geometry.w != width or app.geometry.h != height) {
            app.refreshBottom();
            app.resize(width, height);
        }
        const revision = app.wallpaper_revision;
        app.sync();
        const catalog_changed = self.bar.updateCatalog(app.catalog);
        if (revision != app.wallpaper_revision) app.invalidate();
        const active = app.tick();
        const now = desktop.nowMs();
        const next = app.nextDeadline(now);
        delay.* = if (active) 16 else if (next) |at| @intCast(std.math.clamp(at - now, 1, 60000)) else 0;
        if (self.properties.step(now)) |timeout|
            delay.* = if (delay.* == 0) timeout else @min(delay.*, timeout);
        if (self.keys.key_repeat.timeoutMs(now)) |ms| {
            const timeout: c_int = @intCast(std.math.clamp(ms, 1, 60000));
            delay.* = if (delay.* == 0) timeout else @min(delay.*, timeout);
        }
        if (catalog_changed) delay.* = 1;
        if (self.bar.start.sync(app)) {
            self.bar.layoutMenu();
            self.bar.dirty = true;
            delay.* = 1;
        }
        return app.dirty;
    }

    fn paint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        return from(context).paintLayer(pixels);
    }

    fn menuPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        return from(context).bar.menuPaint(pixels);
    }

    fn paintLayer(self: *Host, pixels: [*c]u32) bool {
        const app = &self.app.?;
        const width = app.geometry.w;
        const height = app.geometry.h;
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels), c.CAIRO_FORMAT_ARGB32, width, height, width * 4) orelse return false;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse return false;
        defer c.cairo_destroy(cr);
        app.paint(cr, &.{ .full = true });
        c.cairo_surface_flush(surface);
        if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS or c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS) return false;
        app.presented();
        return true;
    }

    fn motion(context: ?*anyopaque, x: f64, y: f64, inside: bool) callconv(.c) void {
        const app = &from(context).app.?;
        if (inside) app.motion(x, y) else app.leave();
    }

    fn button(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        const self = from(context);
        if (pressed) self.text_paste.cancel();
        self.app.?.button(code, pressed);
    }

    fn keymap(context: ?*anyopaque, fd: c_int, size: u32) callconv(.c) void {
        const self = from(context);
        const keys = &self.keys;
        keys.reset();
        if (keys.xkb_state) |state| c.xkb_state_unref(state);
        keys.xkb_state = null;
        if (fd >= 0) Keys.keyboard.loadKeymap(keys, fd, size);
        const input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
        var configured = config.input_sources.split(input);
        if (configured.len == 0 and self.managed_seat) configured = config.input_sources.split(.{
            .xkb_layout = self.env.getPosix("XKB_DEFAULT_LAYOUT") orelse "us",
            .xkb_variant = self.env.getPosix("XKB_DEFAULT_VARIANT") orelse "",
        });
        self.sources.setKeymap(if (keys.xkb_state) |state| c.xkb_state_get_keymap(state) else null, self.managed_seat, configured);
    }

    fn modifiers(context: ?*anyopaque, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const self = from(context);
        const state = self.keys.xkb_state orelse return;
        _ = c.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
        if (self.sources.group != group) self.keys.reset();
        self.sources.observe(group);
        Keys.keyboard.readModifiers(&self.keys, state);
        self.app.?.ctrl = self.target.ctrl;
        self.app.?.shift = self.target.shift;
        if (self.target.ctrl or self.target.alt) self.keys.compose.reset();
    }

    fn repeatInfo(context: ?*anyopaque, rate: c_int, delay: c_int) callconv(.c) void {
        from(context).keys.key_repeat.setInfo(rate, delay);
    }

    fn guardPaint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int) callconv(.c) bool {
        const guard = from(context).guard orelse return false;
        guard.paint(pixels, width, height);
        return true;
    }

    fn guardKey(context: ?*anyopaque, code: u32) callconv(.c) void {
        if (code > std.math.maxInt(u32) - 8) return;
        const self = from(context);
        const state = self.keys.xkb_state orelse return;
        // While locked, only a configured plain XKB layout action is allowed.
        // No input-method or other shell action receives these password keys.
        if (self.preferences) |*prefs| {
            const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
            const mods = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
            const sym = c.xkb_state_key_get_one_sym(state, code + 8);
            if (prefs.lookupKeybind(mods, @fromBackingInt(sym))) |action| {
                if (action == .input_source_next or action == .input_source_prev) {
                    self.updateSourceAuthorization();
                    _ = self.sources.cycleLayouts(action == .input_source_next);
                    return;
                }
            }
        }
        self.guard.?.key(state, self.target.ctrl or self.target.alt, code);
    }

    fn guardClear(context: ?*anyopaque) callconv(.c) void {
        const guard = from(context).guard orelse return;
        guard.clear();
        guard.changed();
    }

    fn mediaChanged(context: ?*anyopaque) void {
        const self = from(context);
        self.bar.dirty = true;
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }

    fn sourceSelect(context: *anyopaque, group: u32) bool {
        const self = from(context);
        return self.managed_seat and native.desktop_set_keyboard_group(self.server, group);
    }

    fn sourceChanged(context: *anyopaque) void {
        const self = from(context);
        self.bar.network_presence.input_sources = self.sources.list.len > 1;
        self.bar.sources.changed();
        if (self.guard) |guard| guard.setLayoutLabel(self.sources.activeLayoutLabel());
        notificationChanged(context);
    }

    fn updateSourceAuthorization(self: *Host) void {
        self.sources.authorize(self.managed_seat and native.desktop_keyboard_group_available(self.server));
        self.sources.authorizeMethods(native.desktop_hardware_active(self.server));
    }

    fn networkPresence(context: *anyopaque, presence: config.taskbar_items.Presence) void {
        const self = from(context);
        var next = presence;
        next.input_sources = self.bar.network_presence.input_sources;
        next.transfers = self.bar.network_presence.transfers;
        self.bar.network_presence = next;
        notificationChanged(context);
    }

    fn networkOffline(context: *anyopaque, offline: bool) void {
        const self = from(context);
        self.bar.network_offline = offline;
        notificationChanged(context);
    }

    fn networkInterested(context: *anyopaque) bool {
        return from(context).bar.network.open;
    }

    fn networkChanged(context: *anyopaque) void {
        const self = from(context);
        const available = if (self.network) |m| m.available else false;
        const availability_changed = available != self.network_last_available;
        self.network_last_available = available;
        if (self.bar.network.open) self.bar.network.changed();
        if (availability_changed or self.bar.network.open) notificationChanged(context);
    }

    fn profileManual(_: *anyopaque) void {}

    fn profileChanged(context: *anyopaque) void {
        const self = from(context);
        self.bar.battery.changed();
        if (self.bar.battery.open) notificationChanged(context);
    }

    fn profileConfirmed(context: *anyopaque, _: @import("power_profiles.zig").Profile) void {
        const self = from(context);
        self.bar.battery.failure = null;
    }

    fn profileFailed(context: *anyopaque, message: []const u8) void {
        const self = from(context);
        if (self.bar.battery.open) {
            self.bar.battery.failure = message;
            notificationChanged(context);
        } else if (self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server))) {
            notify(context, message);
        }
    }

    fn profileAnnounced(context: *anyopaque, profile: @import("power_profiles.zig").Profile) void {
        const self = from(context);
        if (self.network_private or (self.managed_seat and native.desktop_hardware_active(self.server))) {
            self.osd.show(.{ .kind = .power_profile, .profile = profile }, ui.anim.nowMs());
            notificationChanged(context);
        }
    }

    fn updateNetworkAuthorization(self: *Host) void {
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

    fn batteryChanged(context: *anyopaque, state: @import("taskbar/battery.zig").State) void {
        const self = from(context);
        _ = self.bar.applyBattery(state);
        const i18n = @import("i18n");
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
            },
        }
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }

    fn audioChanged(context: ?*anyopaque) void {
        const self = from(context);
        self.osd.refreshAudio(&self.audio.snapshot);
        self.bar.dirty = true;
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }

    fn audioKey(context: ?*anyopaque, code: u32) callconv(.c) bool {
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
        if (action == .input_source_next or action == .input_source_prev) {
            self.updateSourceAuthorization();
            return self.sources.cycle(action == .input_source_next);
        }
        if (action == .power_profile_cycle) {
            self.updateNetworkAuthorization();
            const manager = self.power_profiles orelse return false;
            if (!self.bar.battery.can_change) return false;
            if (!manager.isAvailable() or manager.available.count() == 0) {
                manager.refreshConnection();
                return true;
            }
            manager.cycle();
            return true;
        }
        if (action == .brightness_up or action == .brightness_down) {
            if (!self.brightnessAllowed()) return false;
            self.brightness.adjust(self, if (action == .brightness_up) 1 else -1);
            return true;
        }
        const hardware = @import("audio/native_service.zig").keyAction(action) orelse return false;
        if (!self.audio.hardware(hardware)) return false;
        if (@import("taskbar/native_osd.zig").audioState(&self.audio.snapshot, hardware == .mic_mute)) |feedback|
            self.osd.show(feedback, ui.anim.nowMs());
        return true;
    }

    fn mediaKey(context: ?*anyopaque, code: u32) callconv(.c) bool {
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

    fn settingsBrightness(context: *anyopaque) @import("taskbar/native_settings.zig").BrightnessState {
        const self = from(context);
        if (!self.brightnessAllowed()) return .{};
        return .{ .level = self.brightness.level, .failed = self.brightness.failed };
    }

    fn querySettingsBrightness(context: *anyopaque) void {
        const self = from(context);
        if (self.brightnessAllowed()) self.brightness.query(self);
    }

    fn setSettingsBrightness(context: *anyopaque, level: f32) void {
        const self = from(context);
        if (self.brightnessAllowed()) self.brightness.set(self, level);
    }

    fn pointerInput(self: *Host) config.loader.InputConfig {
        var input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
        if (self.pointer_override) |saved| saved.apply(&input);
        return input;
    }

    fn settingsPointer(context: *anyopaque) @import("taskbar/native_settings.zig").PointerState {
        const self = from(context);
        return .{
            .values = @import("native_pointer_preference.zig").Snapshot.fromInput(self.pointerInput()),
            .available = self.managed_seat and native.desktop_pointer_settings_available(self.server),
            .pending = self.pointer_pref_pending,
            .applying = self.pointer_refresh_pending,
            .failed = self.pointer_pref_failed,
        };
    }

    fn setSettingsPointer(context: *anyopaque, change: @import("native_pointer_preference.zig").Change) void {
        const self = from(context);
        self.queuePointerPreference(change) catch {
            self.pointer_pref_failed = true;
            notificationChanged(self);
        };
    }

    fn queuePointerPreference(self: *Host, change: @import("native_pointer_preference.zig").Change) !void {
        if (self.pointer_pref_pending or !settingsPointer(self).available) return error.Unavailable;
        if (!change.valid()) return error.InvalidPreference;
        self.pointer_pref_failed = false;
        if (change.matches(&self.pointerInput())) return;
        const path = try config.path.resolvePath(self.env, a);
        errdefer a.free(path);
        try self.ensureCaptureDisk();
        try self.capture_disk.?.submit(@import("native_pointer_preference.zig").Task(Host), .{ .path = path, .change = change });
        self.pointer_pref_pending = true;
        notificationChanged(self);
    }

    pub fn pointerPreferenceSaved(self: *Host, change: @import("native_pointer_preference.zig").Change, failure: ?anyerror) void {
        self.pointer_pref_pending = false;
        self.pointer_pref_failed = failure != null;
        if (failure == null) {
            const pref = @import("native_pointer_preference.zig");
            self.pointer_override = pref.Snapshot.fromInput(self.pointerInput()).changed(change);
            if (self.preferences) |*prefs| change.apply(&prefs.input);
            self.pointer_refresh_pending = true;
        } else std.log.warn("native pointer defaults: {t}", .{failure.?});
        notificationChanged(self);
    }

    fn verifiedLogin(self: *const Host) bool {
        return self.supervised_session and self.managed_seat and session_activation.shouldPublish(session_activation.viewFromEnviron(self.env));
    }

    fn brightnessAllowed(self: *Host) bool {
        return self.managed_seat and native.desktop_hardware_active(self.server) and
            self.verifiedLogin() and
            self.power != null and self.power.?.loginSessionId() != null;
    }

    fn captureChanged(context: *anyopaque) void {
        notificationChanged(context);
    }

    fn captureReport(context: *anyopaque, title: []const u8, body: []const u8) void {
        const self = from(context);
        _ = self.notifications.postNotification(@import("i18n").tr("Screenshot"), 0, "", title, body, &.{}, 1, false, true, 3500, "", null) catch return;
    }

    fn recordingReport(context: *anyopaque, title: []const u8, body: []const u8) void {
        const self = from(context);
        _ = self.notifications.postNotification(@import("i18n").tr("Screen recording"), 0, "", title, body, &.{}, 1, false, true, 5500, "", null) catch return;
    }

    fn recordingScope(context: *anyopaque, pid: i32) void {
        const self = from(context);
        if (self.app_scopes) |scope| scope.place(pid, "rediwm-recorder");
    }

    fn ensureCaptureDisk(self: *Host) !void {
        if (self.capture_disk == null) self.capture_disk = try @import("config_runtime/disk_lane.zig").For(Host).createWithConfigLock(self, self.io, self.loop, self.env, false);
    }

    fn queueRecording(self: *Host, target: @import("native_screenshot_host.zig").Target) !void {
        if (!@import("native_options").recorder) return error.CaptureUnavailable;
        const token = try self.recording.begin(target);
        errdefer self.recording.stop();
        try self.ensureCaptureDisk();
        try self.capture_disk.?.submit(@import("native_recording.zig").PrepareTask(Host), .{
            .token = token,
            .env = self.env,
            .epoch_sec = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s)),
        });
    }

    pub fn recordingPrepared(self: *Host, token: u64, path: ?[]const u8, failure: ?anyerror) void {
        self.recording.prepared(token, path, failure);
    }

    fn captureSaveValue(self: *Host) bool {
        return self.capture_save_override orelse if (self.preferences) |*prefs| prefs.compositor.screenshot_save_to_disk else true;
    }

    fn queueCapturePreference(self: *Host, desired: bool) !void {
        if (self.capture_save_pending) return error.Busy;
        if (desired == self.captureSaveValue()) {
            self.bar.picker.preferenceSaved(desired, null);
            return;
        }
        const path = try config.path.resolvePath(self.env, a);
        errdefer a.free(path);
        try self.ensureCaptureDisk();
        try self.capture_disk.?.submit(@import("native_capture_preference.zig").Task(Host), .{ .path = path, .enabled = desired });
        self.capture_save_pending = true;
    }

    pub fn capturePreferenceSaved(self: *Host, enabled: bool, failure: ?anyerror) void {
        self.capture_save_pending = false;
        if (failure == null) {
            self.capture_save_override = enabled;
            if (self.preferences) |*prefs| prefs.compositor.screenshot_save_to_disk = enabled;
        } else if (self.screenshot.active()) captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(failure.?));
        if (self.bar.picker.open) self.bar.picker.preferenceSaved(enabled, failure);
        captureChanged(self);
    }

    fn captureOpen(context: ?*anyopaque, head: u32, picker: bool) callconv(.c) bool {
        const self = from(context);
        if (!self.screenshot.active()) return false;
        if (self.bar.picker.open) {
            self.bar.dismiss();
            return true;
        }
        const output = self.screenshot.currentOutput(head) orelse {
            captureReport(self, @import("i18n").tr("Screenshot failed"), "");
            return true;
        };
        if (self.capture_save_pending) return true;
        const save = self.captureSaveValue();
        if (picker) {
            if (output.width < 100 or output.height < 110) {
                captureReport(self, @import("i18n").tr("Screenshot failed"), "");
                return true;
            }
            self.text_paste.cancel();
            self.bar.dismiss();
            self.bar.picker.showMode(output, save, @import("native_options").recorder and self.recording.status() == .idle, .screenshot);
            self.bar.dirty = true;
            self.keys.reset();
            return true;
        }
        self.screenshot.request(.{ .output = output }, save) catch |err|
            captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(err));
        return true;
    }

    fn recordingToggle(context: ?*anyopaque, head: u32, allow_open: bool) callconv(.c) bool {
        const self = from(context);
        if (!@import("native_options").recorder) return false;
        if (self.recording.status() != .idle) {
            self.recording.stop();
            return true;
        }
        if (!allow_open or !self.screenshot.active()) return false;
        if (self.capture_save_pending) return true;
        const output = self.screenshot.currentOutput(head) orelse return false;
        if (output.width < 100 or output.height < 110) return false;
        self.text_paste.cancel();
        self.bar.dismiss();
        self.bar.picker.showMode(output, self.captureSaveValue(), true, .recording);
        self.bar.dirty = true;
        self.keys.reset();
        return true;
    }

    fn windowGap(context: ?*anyopaque) callconv(.c) u32 {
        const self = from(context);
        return if (self.preferences) |*prefs| prefs.compositor.windowGap() else if (native.desktop_layout_enabled(self.server)) 8 else 0;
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

    fn shortcut(context: ?*anyopaque, code: u32) callconv(.c) c_int {
        if (code > std.math.maxInt(u32) - 8) return native.SHORTCUT_NONE;
        const self = from(context);
        const state = self.keys.xkb_state orelse return native.SHORTCUT_NONE;
        const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        const mods: config.keybinds.ModifierMask = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
        const mapping = @import("native_shortcut.zig");
        // A loaded configuration is authoritative, including unbound and
        // explicitly disabled shortcuts. Hard-coded defaults are only for
        // the no-configuration recovery path.
        if (self.preferences) |*prefs| return mapping.configured(prefs.lookupKeybind(mods, @fromBackingInt(sym)), auth_enabled, @import("native_options").recorder);
        return mapping.fallback(mods, sym, auth_enabled, @import("native_options").recorder);
    }

    fn launchShortcut(context: ?*anyopaque, code: u32, action: c_int) callconv(.c) bool {
        const self = from(context);
        if (!native.desktop_hardware_active(self.server) or code > std.math.maxInt(u32) - 8) return false;
        const app = if (self.app) |*value| value else return false;
        const prefs = if (self.preferences) |*value| value else null;
        const state = self.keys.xkb_state orelse return false;
        const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const mods: config.keybinds.ModifierMask = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        const bound = (if (prefs) |cfg| cfg.lookupKeybind(mods, @fromBackingInt(sym)) else @import("native_shortcut.zig").fallbackLaunch(mods, sym)) orelse return false;
        if (@import("native_shortcut.zig").configured(bound, auth_enabled, @import("native_options").recorder) != action) return false;
        const shortcuts = @import("desktop/shortcut_launch.zig");
        const kind: shortcuts.Kind, const command: []const u8 = switch (bound) {
            .spawn => |cmd| .{ shortcuts.classify(cmd), cmd },
            .custom_command => |id| .{ .custom, (prefs orelse return false).shortcut_commands.get(id) orelse return false },
            .open_system_monitor => .{ .monitor, "rediwm-monitor" },
            else => return false,
        };
        self.text_paste.cancel();
        self.bar.dismiss();
        self.bar.layoutMenu();
        self.bar.dirty = true;
        if (kind == .monitor) {
            if (native.desktop_activate_app(self.server, command.ptr, command.len)) {
                self.monitor_pending_until = 0;
                return true;
            }
            if (desktop.nowMs() < self.monitor_pending_until) return true;
        }
        const token = app.beginLaunch();
        if (!app.worker.launchShortcut(kind, command, token)) {
            app.endLaunch();
            return true;
        }
        if (kind == .monitor) self.monitor_pending_until = desktop.nowMs() + 3000;
        return true;
    }

    fn shellShortcut(context: ?*anyopaque, action: c_int) callconv(.c) bool {
        const self = from(context);
        if (!native.desktop_hardware_active(self.server)) return false;
        if (self.app == null) return false;
        self.text_paste.cancel();
        switch (action) {
            native.SHORTCUT_START => {
                const was_open = self.bar.start.open;
                self.bar.dismiss();
                if (!was_open) self.bar.start.show(&self.app.?);
            },
            native.SHORTCUT_LAYOUT_MODE => {
                const enabled = !native.desktop_layout_enabled(self.server);
                self.bar.dismiss();
                self.shell_ime.retire(&self.bar, &self.app.?);
                self.setNativeLayout(enabled);
            },
            native.SHORTCUT_POWER => {
                const was_open = self.bar.power_menu.open;
                self.bar.dismiss();
                if (!was_open) self.bar.openPower();
            },
            else => {
                if (!@import("native_shortcut.zig").isWorkspace(action)) return false;
                self.bar.dismiss();
                self.shell_ime.retire(&self.bar, &self.app.?);
            },
        }
        self.bar.layoutMenu();
        self.bar.dirty = true;
        self.keys.reset();
        return true;
    }

    fn imeField(context: ?*anyopaque, field: [*c]native.struct_desktop_ime_field) callconv(.c) bool {
        const self = from(context);
        if (!native.desktop_hardware_active(self.server)) return false;
        const app = if (self.app) |*value| value else return false;
        field.* = self.shell_ime.query(&self.bar, app) orelse return false;
        return true;
    }

    fn imeClear(context: ?*anyopaque, token: u64) callconv(.c) void {
        const self = from(context);
        if (self.app) |*app| self.shell_ime.clear(&self.bar, app, token);
    }

    fn imeApply(context: ?*anyopaque, token: u64, pre: [*c]const u8, pre_len: usize, cursor: i32, commit: [*c]const u8, commit_len: usize) callconv(.c) void {
        const self = from(context);
        if (!native.desktop_hardware_active(self.server) or pre_len > 16384 or commit_len > 16384) return;
        const app = if (self.app) |*value| value else return;
        const composing = if (pre == null) "" else pre[0..pre_len];
        const committed = if (commit == null) "" else commit[0..commit_len];
        self.text_paste.cancel();
        _ = self.shell_ime.apply(&self.bar, app, token, composing, cursor, committed);
    }

    fn imeOffer(context: ?*anyopaque, token: u64, code: u32) callconv(.c) bool {
        const self = from(context);
        const app = if (self.app) |*value| value else return false;
        const state = self.keys.xkb_state orelse return false;
        if (code > std.math.maxInt(u32) - 8) return false;
        if (c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0) return false;
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        if (sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R) return false;
        if (self.target.ctrl and !self.target.alt) switch (sym) {
            c.XKB_KEY_a, c.XKB_KEY_A, c.XKB_KEY_c, c.XKB_KEY_C, c.XKB_KEY_x, c.XKB_KEY_X, c.XKB_KEY_v, c.XKB_KEY_V => return false,
            else => {},
        };
        if (!self.shell_ime.composing(&self.bar, app, token)) switch (sym) {
            c.XKB_KEY_Escape, c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => return false,
            else => {},
        };
        return true;
    }

    fn imeKey(context: ?*anyopaque, token: u64, code: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const self = from(context);
        if (!native.desktop_hardware_active(self.server) or code > std.math.maxInt(u32) - 8) return;
        const app = if (self.app) |*value| value else return;
        const physical = self.keys.xkb_state orelse return;
        // The virtual keymap is already byte-matched by the direct relay.
        // Use a separate state for its modifiers; do not alter real input.
        const state = c.xkb_state_new(c.xkb_state_get_keymap(physical)) orelse return;
        defer c.xkb_state_unref(state);
        _ = c.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        var buf: [64]u8 = undefined;
        const len = c.xkb_state_key_get_utf8(state, code + 8, &buf, buf.len);
        const ctrl = c.xkb_state_mod_name_is_active(state, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const shift = c.xkb_state_mod_name_is_active(state, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const alt = c.xkb_state_mod_name_is_active(state, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        self.text_paste.cancel();
        _ = self.shell_ime.editKey(&self.bar, app, token, sym, buf[0..@intCast(std.math.clamp(len, 0, 63))], ctrl, shift, alt, logo);
    }

    fn key(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
        const self = from(context);
        const keys = &self.keys;
        if (!pressed) return keys.key_repeat.release(code);
        self.text_paste.cancel();
        if (self.app) |*app| self.shell_ime.interrupt(&self.bar, app);
        const state = keys.xkb_state orelse return;
        keys.deliverKey(code);
        Keys.keyboard.armRepeat(keys, state, code);
    }

    fn blur(context: ?*anyopaque) callconv(.c) void {
        const self = from(context);
        self.text_paste.cancel();
        self.keys.reset();
        self.shell_ime.retire(&self.bar, &self.app.?);
        self.bar.dismiss();
        self.app.?.keyboardLeft(false);
    }

    fn panelStep(context: ?*anyopaque, width: c_int, height: c_int, revision: u64, box: [*c]native.struct_panel_box, delay: [*c]c_int) callconv(.c) bool {
        const self = from(context);
        if (self.bar.picker.open and !self.pickerStillValid()) self.bar.dismiss();
        self.updateNetworkAuthorization();
        self.updateSourceAuthorization();
        self.bar.tray.authorize(native.desktop_hardware_active(self.server));
        var recording_delay: c_int = 0;
        if (self.recording.step(@import("platform").clock.monotonicMs(), &recording_delay)) self.bar.dirty = true;
        const changed = self.bar.step(self.server, width, height, revision, @ptrCast(box), @ptrCast(delay), box.*.repaint_probe);
        if (recording_delay > 0 and (delay.* == 0 or recording_delay < delay.*)) delay.* = recording_delay;
        return changed;
    }

    fn tooltipTarget(self: *Host) ?@import("taskbar/native_tooltip.zig").Target {
        if (!self.screenshot.active() or (self.bar.picker.open and !self.pickerStillValid())) return null;
        return self.bar.captureTooltip();
    }

    fn tooltipStep(context: ?*anyopaque, box: [*c]native.struct_osd_box, head: [*c]u32, delay: [*c]c_int) callconv(.c) bool {
        const self = from(context);
        const changed = self.tooltip.step(self.tooltipTarget(), ui.anim.nowMs(), @ptrCast(delay));
        const bounds = self.tooltip.box;
        box.* = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height };
        head.* = if (self.tooltip.target) |target| target.head else 0;
        return changed;
    }

    fn tooltipPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        return from(context).tooltip.paint(pixels);
    }

    fn tooltipVisible(context: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        return self.tooltip.visibleFor(self.tooltipTarget());
    }

    fn osdStep(context: ?*anyopaque, box: [*c]native.struct_osd_box, delay: [*c]c_int) callconv(.c) bool {
        const self = from(context);
        const room = if (self.bar.visible) self.bar.work else self.bar.output;
        const changed = self.osd.step(room, ui.anim.nowMs(), @ptrCast(delay));
        const bounds = self.osd.box;
        box.* = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height };
        return changed;
    }

    fn osdPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        return from(context).osd.paint(pixels);
    }

    fn panelVisibility(context: ?*anyopaque, visible: bool) callconv(.c) void {
        const self = from(context);
        const bar = &self.bar;
        const changed = bar.visible != visible;
        bar.visible = visible;
        if (!visible) {
            if (!bar.picker.open) bar.dismiss();
            bar.notices.box = .{};
            bar.notices.pointer = null;
            bar.notices.pressed = null;
        }
        // Locked and fullscreen-covered scenes never publish a stale
        // anchored preview, even if a D-Bus notification arrives mid-frame.
        self.notifications.setPresentation(!visible, bar.menuOpen(), !visible);
        if (changed) {
            bar.dirty = true;
            if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
        }
    }

    fn menuOpen(context: ?*anyopaque) callconv(.c) bool {
        return from(context).bar.menuOpen();
    }

    fn pickerStillValid(self: *Host) bool {
        if (!self.bar.picker.open) return false;
        const original = self.bar.picker.output orelse return false;
        const current = self.screenshot.currentOutput(original.head) orelse return false;
        return std.meta.eql(current, original);
    }

    fn capturePickerOpen(context: ?*anyopaque) callconv(.c) bool {
        return from(context).pickerStillValid();
    }

    fn capturePickerHead(context: ?*anyopaque) callconv(.c) u32 {
        const self = from(context);
        return if (self.pickerStillValid()) self.bar.picker.output.?.head else 0;
    }

    fn menuVisible(context: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        if (self.bar.picker.open and !self.pickerStillValid()) return false;
        return self.bar.menuVisible();
    }

    fn menuScrim(context: ?*anyopaque) callconv(.c) u32 {
        if (!from(context).bar.power_menu.open) return 0;
        return @import("taskbar/types.zig").Color.fromRgba(ui.theme.global.power_menu_backdrop).argb();
    }

    fn panelPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        from(context).bar.paint(pixels) catch return false;
        return true;
    }

    fn panelMotion(context: ?*anyopaque, x: f64, y: f64, inside: bool, changed: [*c]bool) callconv(.c) bool {
        const self = from(context);
        return self.bar.motion(self.server, x, y, inside, @ptrCast(changed));
    }

    fn panelScroll(context: ?*anyopaque, delta: f64, discrete: i32) callconv(.c) bool {
        const self = from(context);
        if (self.bar.picker.open or self.bar.workspace_menu.open) return true;
        const pixels = ui.widgets.scroll_container.axisDeltaPx(delta, discrete);
        self.bar.tray.authorize(native.desktop_hardware_active(self.server));
        if ((self.bar.tray.open() or !self.bar.menuOpen()) and self.bar.tray.scroll(pixels, discrete)) {
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return true;
        }
        const changed = if (self.bar.settings.open) self.bar.settings.scroll(pixels) else if (self.bar.volume.open) self.bar.volume.scroll(delta, discrete, self.target.shift) else if (self.bar.network.open) self.bar.network.scroll(pixels) else if (self.bar.sources.open) self.bar.sources.scroll(pixels) else if (self.bar.emoji.open) self.bar.emoji.wheel(pixels) else if (self.bar.transfers.open) self.bar.transfers.scrollBy(pixels) else if (self.bar.notices.open) self.bar.notices.wheel(pixels) else self.bar.start.scroll(pixels);
        if (!changed) return false;
        self.bar.dirty = true;
        return true;
    }

    fn panelButton(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) u64 {
        const self = from(context);
        if (pressed) self.text_paste.cancel();
        self.updateNetworkAuthorization();
        self.updateSourceAuthorization();
        self.bar.tray.authorize(native.desktop_hardware_active(self.server));
        if (self.bar.picker.open and !self.pickerStillValid()) {
            self.bar.dismiss();
            return 0;
        }
        const open = self.bar.menuOpen();
        const id = self.bar.button(self.server, code, pressed, &self.app.?);
        self.runTransferIntent();
        self.runWorkspaceSelection();
        if (self.bar.audio_feedback) {
            self.bar.audio_feedback = false;
            if (@import("taskbar/native_osd.zig").audioState(&self.audio.snapshot, false)) |feedback|
                self.osd.show(feedback, ui.anim.nowMs());
        }
        if (self.bar.picker.takePreference()) |desired| self.queueCapturePreference(desired) catch |err| self.capturePreferenceSaved(desired, err);
        if (self.bar.picker.take()) |target| {
            // Keep the retired picker invisible during capture submission.
            // repaint() reorders the scene before the capture ticket stages.
            const mode = self.bar.picker.mode;
            const save = self.bar.picker.save_to_disk;
            native.desktop_capture_picker_retire(self.server);
            if (mode == .recording) {
                self.queueRecording(target) catch |err| recordingReport(self, @import("i18n").tr("Recording failed"), @errorName(err));
            } else self.screenshot.request(target, save) catch |err|
                captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(err));
            self.bar.picker.dismiss();
            self.bar.dirty = true;
        }
        self.runPowerSelection();
        self.runEmojiSelection();
        if (open != self.bar.menuOpen()) self.keys.reset();
        return id;
    }

    fn emojiOpen(context: ?*anyopaque, target: [*c]const native.struct_emoji_target) callconv(.c) bool {
        const self = from(context);
        if (self.bar.menuOpen() or target == null or !native.desktop_emoji_valid(self.server, target)) return false;
        self.emoji_target = target.*;
        self.emoji_note = null;
        const app = &self.app.?;
        if (target.*.desktop and app.notes.focus != null and app.notes.items.items.len != 0 and !app.menu and app.edit == .none)
            self.emoji_note = app.notes.front().id;
        self.text_paste.cancel();
        self.bar.emoji.show();
        self.bar.layoutMenu();
        self.bar.dirty = true;
        self.keys.reset();
        return true;
    }

    const PasteKeys = struct { code: u32, modifiers: u32, group: u32 };
    fn pasteCode(map: *c.xkb_keymap, group: u32) ?u32 {
        var keycode = @max(@as(u32, 8), c.xkb_keymap_min_keycode(map));
        const end = c.xkb_keymap_max_keycode(map);
        while (keycode <= end) : (keycode += 1) {
            var syms: [*c]const c.xkb_keysym_t = null;
            const count = c.xkb_keymap_key_get_syms_by_level(map, keycode, group, 0, &syms);
            if (count > 0) for (syms[0..@intCast(count)]) |sym| {
                if (c.xkb_keysym_to_lower(sym) == c.XKB_KEY_v) return keycode - 8;
            };
        }
        return null;
    }

    fn pasteKeys(self: *Host, terminal: bool) ?PasteKeys {
        const state = self.keys.xkb_state orelse return null;
        const map = c.xkb_state_get_keymap(state) orelse return null;
        const ctrl = c.xkb_keymap_mod_get_index(map, "Control");
        const shift = c.xkb_keymap_mod_get_index(map, "Shift");
        if (ctrl >= 32 or (terminal and shift >= 32)) return null;
        const mods = (@as(u32, 1) << @intCast(ctrl)) | (if (terminal) @as(u32, 1) << @intCast(shift) else 0);
        var group = c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE);
        const code = pasteCode(map, group) orelse blk: {
            group = 0;
            break :blk pasteCode(map, 0) orelse return null;
        };
        return .{ .code = code, .modifiers = mods, .group = group };
    }

    fn runEmojiSelection(self: *Host) void {
        const choice = self.bar.emoji.take() orelse return;
        const entry = @import("emoji/model.zig").get(choice.id) orelse return;
        const target = self.emoji_target;
        if (!native.desktop_emoji_valid(self.server, &target)) {
            self.bar.emoji.dismiss();
            self.bar.layoutMenu();
            self.bar.dirty = true;
            return;
        }
        if (choice.insert and self.emoji_note != null) {
            const app = &self.app.?;
            if (target.desktop and app.notes.focus != null and app.notes.items.items.len != 0 and app.notes.front().id == self.emoji_note.? and !app.menu and app.edit == .none) {
                if (@import("desktop/note_input.zig").tryPaste(app, entry.glyph)) {
                    self.bar.emoji.accepted(entry.id);
                    app.invalidate();
                } else self.bar.emoji.dismiss();
            } else self.bar.emoji.dismiss();
        } else {
            // Publish while the picker has authorized keyboard focus. The
            // seat then validates the original window and selection epoch
            // again after the modal has closed, before sending any keys.
            if (!native.desktop_clipboard_text(self.server, entry.glyph.ptr, entry.glyph.len)) {
                self.bar.emoji.dismiss();
            } else {
                self.bar.emoji.accepted(entry.id);
                if (choice.insert and target.map_id != 0) if (self.pasteKeys(target.terminal)) |keys| {
                    _ = native.desktop_emoji_paste(self.server, &target, keys.code, keys.modifiers, keys.group);
                };
            }
        }
        self.emoji_note = null;
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }

    fn setNativeLayout(self: *Host, enabled: bool) void {
        native.desktop_layout_set(self.server, enabled);
        // Choose the configured profile for this session without changing
        // the user's installed default desktop preferences.
        if (self.preferences) |*prefs| prefs.compositor.desktop_mode = if (enabled) .tiling else .classic;
    }

    fn runWorkspaceSelection(self: *Host) void {
        const id = self.bar.workspace_selection orelse return;
        self.bar.workspace_selection = null;
        if (!native.desktop_hardware_active(self.server)) return;
        self.text_paste.cancel();
        self.bar.dismiss();
        if (self.app) |*app| self.shell_ime.retire(&self.bar, app);
        const menu = @import("taskbar/native_workspace_menu.zig");
        switch (id) {
            menu.classic_id => self.setNativeLayout(false),
            menu.tiling_id => self.setNativeLayout(true),
            menu.floating_id => _ = native.desktop_layout_workspace_toggle(self.server),
            else => _ = native.desktop_workspace_select(self.server, id),
        }
        native.desktop_workspace_state(self.server, &self.bar.workspace_state);
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }

    fn runTransferIntent(self: *Host) void {
        const intent = self.bar.transfer_intent orelse return;
        self.bar.transfer_intent = null;
        const client = self.transfer_client orelse return;
        if (!native.desktop_hardware_active(self.server) or !@import("taskbar/native_transfers.zig").valid(intent, &client.model, client.connection_epoch)) return;
        const home = self.env.getPosix("HOME") orelse "/";
        switch (intent.role) {
            .pause_all => {
                const resume_all = client.model.summary().all_paused;
                for (client.model.liveJobs()) |job| {
                    if (job.cancel_requested or job.state.isTerminal() or job.state == .seeding or job.choose_files or job.kind == .extract) continue;
                    if (resume_all and job.state == .paused) client.control(.@"resume", job.id);
                    if (!resume_all and job.state != .paused) client.control(.pause, job.id);
                }
            },
            .pause => if (client.model.find(intent.id)) |job| client.control(if (job.state == .paused) .@"resume" else .pause, job.id),
            .@"resume" => client.control(.@"resume", intent.id),
            .cancel => client.control(.cancel, intent.id),
            .stop_seeding => client.control(.pause, intent.id),
            .resolve, .choose, .destination => {
                const job = client.model.find(intent.id) orelse return;
                client.openWindow(if (job.destination.len > 0) job.destination.slice() else home, if (intent.role == .destination) null else job.id);
                self.bar.transfers.dismiss();
            },
            .done_row, .show => {
                for (client.model.doneJobs()) |job| if (job.id == intent.id) {
                    client.openWindow(job.destination.slice(), null);
                    break;
                };
                self.bar.transfers.dismiss();
            },
            .open_files => {
                client.openWindow(home, null);
                self.bar.transfers.dismiss();
            },
            .dismiss_done => client.dismissDone(intent.id),
            .clear_done => client.clearDone(),
            else => return,
        }
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }

    fn runPowerSelection(self: *Host) void {
        const action = self.bar.power_menu.take() orelse return;
        self.bar.layoutMenu();
        self.bar.dirty = true;
        switch (action) {
            .lock_screen => if (auth_enabled) {
                _ = native.desktop_lock_pending(self.server);
            },
            .quit => native.desktop_session_quit(self.server),
            .reboot, .poweroff, .@"suspend" => if (self.power_actions) |*power| {
                const kind: @import("session/power.zig").Kind = switch (action) {
                    .reboot => .reboot,
                    .poweroff => .poweroff,
                    .@"suspend" => .@"suspend",
                    else => unreachable,
                };
                if (!power.request(kind)) self.notifyPowerUnavailable();
            } else self.notifyPowerUnavailable(),
            else => {},
        }
    }

    fn notifyPowerUnavailable(self: *Host) void {
        powerFailure(self, @import("i18n").tr("Power action failed"), @import("i18n").tr("Not available on this system."));
    }

    fn bind(context: ?*anyopaque, registry: ?*anyopaque, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
        from(context).bar.inspection.bind(@ptrCast(@alignCast(registry.?)), name, std.mem.span(interface), version);
    }

    fn attach(context: ?*anyopaque, surface: ?*anyopaque) callconv(.c) void {
        const bar = &from(context).bar;
        bar.inspection.attach(@ptrCast(@alignCast(surface.?)), bar, Bar.snapshot);
    }

    fn unbind(context: ?*anyopaque) callconv(.c) void {
        from(context).bar.inspection.deinit();
    }

    fn stop(context: ?*anyopaque) callconv(.c) void {
        const self = from(context);
        const app = &self.app.?;
        self.properties.retire();
        self.text_paste.cancel();
        self.clipboard_writers.cancel();
        self.closeBenchmark();
        self.recording.deinit();
        self.screenshot.deinit();
        if (self.capture_disk) |disk| disk.destroy();
        self.capture_disk = null;
        self.readiness.deinit();
        if (@import("native_options").xwayland) self.xserver.deinit();
        if (self.power_actions) |*actions| actions.deinit();
        self.brightness.deinit(self);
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
        if (self.cursor_theme) |*theme| theme.deinit();
        const worker = app.worker;
        app.deinit();
        worker.stopAndJoin();
        desktop_host.takeChildren(worker, self, self.loop);
        worker.deinit();
        if (self.app_scopes) |scope| scope.destroy();
        self.app = null;
    }

    fn deinit() void {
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
    var host = Host{ .io = init.io, .env = env, .socket = socket, .managed_seat = managed, .supervised_session = supervised };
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
    defer host.properties.finish();
    host.preferences = host.loadPreferences();
    defer if (host.preferences) |*prefs| prefs.deinit();
    const callbacks = native.struct_desktop_host{
        .context = &host,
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
        .session_ready = if (supervised) Host.sessionReady else null,
        .announce_lock = Host.announceLock,
        .guard_paint = if (auth_enabled) Host.guardPaint else null,
        .guard_key = if (auth_enabled) Host.guardKey else null,
        .guard_clear = if (auth_enabled) Host.guardClear else null,
        .lock_covered = if (auth_enabled) Host.lockCovered else null,
        .start = Host.start,
        .stop = Host.stop,
        .allow_global = Host.allowGlobal,
        .monitor_settings = Host.monitorSettings,
        .output_scale = Host.outputScale,
        .input_settings = Host.inputSettings,
        .pointer_info = if (kms) Host.pointerInfo else null,
        .pointer_settings = if (kms) Host.pointerSettings else null,
        .pointer_multiplier = if (kms) Host.pointerMultiplier else null,
        .touch_info = if (kms) Host.touchInfo else null,
        .touch_output = if (kms) Host.touchOutput else null,
        .step = Host.step,
        .paint = Host.paint,
        .motion = Host.motion,
        .button = Host.button,
        .keymap = Host.keymap,
        .modifiers = Host.modifiers,
        .repeat = Host.repeatInfo,
        .window_gap = Host.windowGap,
        .float_app = Host.floatApp,
        .shortcut = Host.shortcut,
        .shell_shortcut = Host.shellShortcut,
        .launch_shortcut = Host.launchShortcut,
        .ime_field = Host.imeField,
        .ime_clear = Host.imeClear,
        .ime_apply = Host.imeApply,
        .ime_offer = Host.imeOffer,
        .ime_key = Host.imeKey,
        .audio_key = Host.audioKey,
        .media_key = Host.mediaKey,
        .emoji_open = Host.emojiOpen,
        .capture_open = Host.captureOpen,
        .recording_toggle = Host.recordingToggle,
        .key = Host.key,
        .blur = Host.blur,
        .panel_step = Host.panelStep,
        .panel_visibility = Host.panelVisibility,
        .panel_paint = Host.panelPaint,
        .menu_open = Host.menuOpen,
        .menu_visible = Host.menuVisible,
        .capture_picker_open = Host.capturePickerOpen,
        .capture_picker_head = Host.capturePickerHead,
        .menu_scrim = Host.menuScrim,
        .menu_paint = Host.menuPaint,
        .osd_step = Host.osdStep,
        .osd_paint = Host.osdPaint,
        .tooltip_step = Host.tooltipStep,
        .tooltip_paint = Host.tooltipPaint,
        .tooltip_visible = Host.tooltipVisible,
        .panel_motion = Host.panelMotion,
        .panel_button = Host.panelButton,
        .panel_scroll = Host.panelScroll,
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
    _ = @import("snap_model.zig");
    _ = @import("native_shortcut.zig");
    _ = @import("native_desktop_properties.zig");
    _ = @import("native_shell_ime.zig");
    _ = @import("transfers/client_core.zig");
    _ = @import("taskbar/native_transfers.zig");
    _ = @import("taskbar/native_workspace_menu.zig");
    _ = @import("session/autostart_policy.zig");
    _ = @import("native_pointer_preference.zig");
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
    _ = @import("capture/clipboard_grant.zig");
    _ = @import("screenshot/worker.zig");
    _ = @import("native_screenshot_host.zig");
    _ = @import("taskbar/native_capture_picker.zig");
    _ = @import("native_capture_preference.zig");
    _ = @import("capture/folder_history.zig");
    _ = @import("capture/recording_receipt.zig");
    _ = @import("native_recording.zig");
    _ = @import("taskbar/native_tooltip.zig");
    _ = @import("brightness.zig");
    _ = @import("taskbar/native_osd.zig");
    _ = @import("session/native_battery.zig");
    _ = @import("power_profiles.zig");
    _ = @import("native_keyboard_group.zig");
    _ = @import("input_sources/native.zig");
    _ = @import("input_sources/model.zig");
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
