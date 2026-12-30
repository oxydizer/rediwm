//! Follows the config file while the native desktop runs, whoever saves it:
//! rediwm-settings, the desktop's own menus or an editor. Reading, parsing and
//! theme packs stay on the config lane; the main thread swaps the preferences
//! and applies what differs. `config_runtime/watcher.zig` is the wlroots
//! compositor's. The directory watch is the only wakeup.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const config = @import("config");
const i18n = @import("i18n");
const platform = @import("platform");
const wl = @import("wayland").server.wl;
const theme_settings = @import("app_kit").settings;
const session = @import("native_session.zig");
const live = @import("native_settings.zig");
const Worker = @import("desktop/watcher.zig").Worker;
const Host = @import("native_desktop.zig").Host;
const Ipc = @import("ipc/native_server.zig");
const protocol = @import("ipc/protocol.zig");
const contract = @import("native_reload_contract.zig");
const loader = config.loader;
const a = std.heap.c_allocator;
const log = std.log.scoped(.config);

/// The reload's part of the host.
pub const State = struct {
    watcher: ?platform.watch.Watcher = null,
    source: ?*wl.EventSource = null,
    path: []const u8 = "",
    /// The directory is missing; its nearest parent is watched.
    waiting: bool = false,
    inflight: bool = false,
    dirty: bool = false,
    outcome: contract.Outcome = .{},

    /// Unsaved text that is shown, or being read.
    preview: contract.Preview = .{},
    /// Preferences were applied without their theme (`apply`).
    look_stale: bool = false,
    /// Reading the saved file could not be queued. The next finished read asks
    /// again.
    owed: bool = false,
    /// The mode in the file. The session can have another for now.
    saved_mode: loader.DesktopMode = .classic,
    /// Settings whose displays still work, after a file named a mode the
    /// hardware refused. The refused ones are not tried again.
    fallback: ?loader.Config = null,
    /// Cursor pixels the input code may still draw.
    retired_cursors: std.ArrayList(ui.xcursor.Theme) = .empty,
};

pub fn start(self: *Host) !void {
    const state = &self.config_reload;
    state.path = try config.path.resolvePath(self.env, a);
    state.watcher = platform.watch.Watcher.init() catch return error.WatchFailed;
    watch(state);
    state.source = try self.loop.addFd(*Host, state.watcher.?.fd, .{ .readable = true }, ready, self);
}

pub fn stop(self: *Host) void {
    const state = &self.config_reload;
    if (state.source) |source| source.remove();
    if (state.watcher) |*watcher| watcher.deinit();
    state.source = null;
    state.watcher = null;
    state.preview.client = null;
    a.free(state.path);
    state.path = "";
}

/// After everything that borrows from the preferences.
pub fn deinit(self: *Host) void {
    const state = &self.config_reload;
    if (state.fallback) |*kept| kept.deinit();
    state.fallback = null;
    retireCursors(state);
    state.retired_cursors.deinit(a);
}

fn watch(state: *State) void {
    const directory = std.fs.path.dirname(state.path) orelse ".";
    // Completed writes and replacements only: never a half-written file.
    state.waiting = state.watcher.?.add(directory, .{ .written = true, .moved_to = true }) == null;
    if (state.waiting) _ = state.watcher.?.addOrParent(directory, .{ .created = true, .moved_to = true });
}

const Seen = struct {
    name: []const u8,
    saved: bool = false,

    fn event(self: *Seen, ev: platform.watch.Event) void {
        if (ev.name.len != 0 and !std.mem.eql(u8, ev.name, self.name)) return;
        if (ev.flags.matches(.{ .written = true, .moved_to = true })) self.saved = true;
    }
};

fn ready(_: c_int, _: wl.EventMask, self: *Host) c_int {
    const state = &self.config_reload;
    var seen: Seen = .{ .name = std.fs.path.basename(state.path) };
    state.watcher.?.drain(&seen, Seen.event) catch {};
    if (state.waiting) {
        watch(state);
        // The file can have been written before the directory was watched.
        if (!state.waiting) seen.saved = true;
    }
    if (seen.saved) request(self, .saved);
    return 0;
}

pub fn request(self: *Host, purpose: enum { saved, theme }) void {
    const state = &self.config_reload;
    state.preview.client = null;
    if (purpose == .saved and state.inflight) {
        state.dirty = true;
        return;
    }
    submit(self, null, null, purpose == .theme, null) catch |err| {
        state.owed = true;
        finished(self, err);
        return log.warn("could not reload the config: {t}", .{err});
    };
    state.owed = false;
    if (purpose == .saved) state.inflight = true;
}

/// Shows config text nobody saved. Any real save replaces it.
pub fn preview(self: *Host, client: u64, text: []const u8) !void {
    const state = &self.config_reload.preview;
    try submit(self, text, state.next(client), false, null);
    // Only now: a refused step must not take over what another client shows.
    state.begin(client);
}

/// The saved file is what counts again: the preview ended, or its client left.
pub fn endPreview(self: *Host, client: u64) void {
    if (self.config_reload.preview.end(client)) request(self, .saved);
}

/// Every explicit request owns its own completion; unlike file-watch
/// notifications it cannot be coalesced into another request.
pub fn reloadForClient(context: *anyopaque, caller: Ipc.Caller) !void {
    const self = Host.from(context);
    if (self.config_reload.path.len == 0) return error.NoConfigPath;
    try submit(self, null, null, false, caller);
}

pub fn configLoaded(context: *anyopaque, seq: u64) protocol.ConfigLoadedEvent {
    const state = Host.from(context).config_reload.outcome;
    return .{ .seq = seq, .generation = state.generation, .failed = state.last_error != null, .error_name = state.last_error };
}

fn finished(self: *Host, result: anyerror!void) void {
    self.config_reload.outcome.loaded(result);
    if (self.ipc) |ipc| ipc.configLoaded();
}

fn submit(self: *Host, text: ?[]const u8, ticket: ?u64, theme_changed: bool, reply: ?Ipc.Caller) !void {
    try self.ensureCaptureDisk();
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const mem = arena.allocator();
    try self.capture_disk.?.submit(Load, .{
        .path = try mem.dupe(u8, self.config_reload.path),
        .text = if (text) |value| try mem.dupe(u8, value) else null,
        .arena = arena,
        .env = self.env,
        .preview = ticket,
        .theme_changed = theme_changed,
        .reply = if (reply) |caller| try caller.own(mem) else null,
        .preview_revision = self.config_reload.preview.revision,
    });
}

const Load = struct {
    pub const lock_config = true;
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    text: ?[]const u8,
    preview: ?u64,
    env: std.process.Environ,
    theme_changed: bool,
    reply: ?Ipc.Caller = null,
    preview_revision: u64 = 0,
    result: anyerror!loader.Config = error.NotFinished,
    look: ?theme_settings.ThemeUpdate = null,

    pub fn run(self: *Load, io: std.Io) void {
        // Native apps compare modification times: an upgraded theme has to
        // reach them without rewriting an identical config.
        if (self.theme_changed) std.Io.Dir.cwd().setTimestamps(io, self.path, .{ .modify_timestamp = .now }) catch |err|
            log.warn("could not signal a theme update: {t}", .{err});
        self.result = if (self.text) |text| loader.loadFromBytes(a, text, self.path, self.env, io) else loader.load(self.path, a, io, self.env);
        if (self.result) |_| self.look = readLook(self.env, io, self.text) else |_| {}
    }

    pub fn complete(self: *Load, host: *Host) void {
        const state = &host.config_reload;
        // Its place in the queue is free now.
        defer if (state.owed) request(host, .saved);
        // Classic reports a completed read (including a failed parse) as
        // Handled; the config_loaded event and status carry its outcome.
        defer if (self.reply) |caller| if (host.ipc) |ipc| ipc.reply(caller, {});
        if (self.reply != null and host.session_locked) return;
        if (self.preview) |ticket| {
            if (!state.preview.shows(ticket)) return;
        } else if (!self.theme_changed and self.reply == null) {
            state.inflight = false;
            if (state.dirty) {
                state.dirty = false;
                return request(host, .saved);
            }
        }
        const loaded = self.result catch |err| {
            if (self.preview != null and state.preview.failed()) {
                log.warn("ending a preview that cannot be read: {t}", .{err});
                return request(host, .saved);
            }
            if (self.preview == null) finished(host, err);
            return log.warn("keeping the previous config: {t}", .{err});
        };
        self.result = error.Transferred;
        if (self.reply != null) {
            state.preview.replaceSaved(self.preview_revision);
        } else state.preview.shown = self.preview;
        const look = self.look;
        self.look = null;
        apply(host, loaded, look, self.theme_changed);
        if (self.preview == null) finished(host, {});
    }

    pub fn deinit(self: *Load) void {
        if (self.result) |*loaded| loaded.deinit() else |_| {}
        if (self.look) |look| look.deinit();
        self.arena.deinit();
    }
};

/// The theme as the shell's widgets read it, with `REDIWM_THEME` over it.
pub fn readLook(env: std.process.Environ, io: std.Io, text: ?[]const u8) ?theme_settings.ThemeUpdate {
    var settings = theme_settings.Settings.init(a, env) catch return null;
    defer settings.deinit(a);
    settings.preview = text;
    return settings.poll(a, io);
}

fn textEql(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, first, second);
}

fn outputsEql(first: []const loader.OutputConfig, second: []const loader.OutputConfig) bool {
    return loader.outputsEql(first, second) and loader.outputsHdrEql(first, second);
}

fn packEql(first: ?config.theme_pack.Pack, second: ?config.theme_pack.Pack) bool {
    const one = first orelse return second == null;
    const two = second orelse return false;
    return textEql(one.root, two.root) and textEql(one.bytes, two.bytes) and textEql(one.icon_theme, two.icon_theme);
}

fn taskbarEql(first: loader.CompositorConfig, second: loader.CompositorConfig) bool {
    return std.meta.eql(first.taskbar_items, second.taskbar_items) and first.taskbar_position == second.taskbar_position and
        first.taskbar_alignment == second.taskbar_alignment and first.taskbar_icons_only == second.taskbar_icons_only;
}

/// Takes `loaded`, and `look` when the file was read for its theme too. All
/// that borrows from the old preferences is pointed at the new ones before the
/// old go.
pub fn apply(self: *Host, loaded: loader.Config, look: ?theme_settings.ThemeUpdate, theme_changed: bool) void {
    const state = &self.config_reload;
    // Compared with the defaults, which is what no file means.
    var old = self.preferences orelse loader.Config{ .arena = .init(a) };
    const had_mode = state.saved_mode;
    self.preferences = loaded;
    const now = &self.preferences.?;
    state.saved_mode = now.compositor.desktop_mode;
    const effective = live.effectiveMode(self);
    if (state.saved_mode != had_mode) {
        if (state.saved_mode.tiled()) native.desktop_layout_set_scrolling(self.server, state.saved_mode == .scrolling);
        native.desktop_layout_set(self.server, state.saved_mode.tiled());
        now.compositor.desktop_mode = live.effectiveMode(self);
    } else now.compositor.desktop_mode = effective;

    // The file has what these menus saved.
    if (!self.capture_save_pending) self.capture_save_override = null;
    if (!self.pointer_pref_pending) self.pointer_override = null;

    self.notifications.rules = now.notification_rules;
    if (old.notifications.dnd != now.notifications.dnd) self.notifications.setDnd(now.notifications.dnd);
    self.battery_warning.threshold = now.power.low_battery_percent;
    // The firmware keeps it, so never for a preview.
    if (state.preview.shown == null) {
        self.battery.setChargeLimit(now.power.chargeLimit());
        self.power_policy.power = now.power;
        self.power_policy.update(self);
    }

    const region_changed = !loader.regionEql(old.region, now.region);
    if (region_changed) applyRegion(self);
    self.bar.applyPreferences(now);
    if (region_changed or !taskbarEql(old.compositor, now.compositor)) {
        startSections(self);
        self.bar.dirty = true;
    }
    applyLook(self, &old, now, look, theme_changed or region_changed);
    applyInput(self, &old, now);
    const old_cursor = session.cursorSelection(self.env, &old);
    const new_cursor = session.cursorSelection(self.env, now);
    if (region_changed or old_cursor.size != new_cursor.size or !textEql(old_cursor.name, new_cursor.name))
        updateChildEnv(self) catch |err| log.warn("launch environment: {t}", .{err});
    // Each repaint works out the rims and decoration modes again.
    if (old.compositor.inactive_dim != now.compositor.inactive_dim or old.compositor.inactive_dim_amount != now.compositor.inactive_dim_amount or
        old.compositor.inactive_opacity != now.compositor.inactive_opacity or old.window_rules.len != 0 or now.window_rules.len != 0 or old.compositor.windowGap() != now.compositor.windowGap() or old.compositor.window_controls != now.compositor.window_controls or
        old.compositor.otherAppChrome() != now.compositor.otherAppChrome()) native.desktop_repaint(self.server);
    native.desktop_window_rules_refresh(self.server);
    if (self.ipc) |ipc| {
        ipc.checkAllowances();
        ipc.windowsChanged();
    }

    const color_changed = !loader.nightLightEql(old.night_light, now.night_light) or !loader.outputsColorEql(old.outputs, now.outputs) or region_changed;
    const kept = applyOutputs(self, &old, now);
    // On the displays as they are now.
    if (color_changed) @import("native_night_light.zig").update(self);
    if (!kept) old.deinit();
    if (self.app) |*app| Worker.signal(app.worker.wake_main);
    live.changed(self);
}

/// True when `old` was kept because its displays are the ones that work.
fn applyOutputs(self: *Host, old: *loader.Config, now: *loader.Config) bool {
    const state = &self.config_reload;
    // Refused already: nothing to try until the file says something else.
    if (outputsEql(old.outputs, now.outputs)) return false;
    var working = state.fallback;
    state.fallback = null;
    if (native.desktop_outputs_apply(self.server) != native.OUTPUTS_REFUSED) {
        if (working) |*previous| previous.deinit();
        return false;
    }
    log.warn("the saved display settings were refused; keeping the previous ones", .{});
    const kept = working == null;
    state.fallback = working orelse old.*;
    if (native.desktop_outputs_restore(self.server) == native.OUTPUTS_REFUSED) {
        log.err("the previous display settings were refused too", .{});
        native.desktop_session_failed(self.server);
    }
    return kept;
}

fn applyRegion(self: *Host) void {
    const region = self.preferences.?.region;
    if (i18n.setLanguage(i18n.chosen(region.language, self.env), &ui.text.canDraw)) ui.text.languageChanged();
    // Also back to the inherited zone, which the start never has to do.
    @import("config_runtime/region.zig").applyTimezone(a, region.timezone, self.env.getPosix("TZ")) catch |err|
        log.warn("time zone: {t}", .{err});
}

/// Services a section needs once it is shown. One hidden again keeps its own.
pub fn startSections(self: *Host) void {
    const sections = &self.bar.sections;
    if (sections.shown(.transfers) and self.transfer_client == null) self.startTransfers();
    if (sections.shown(.tray)) self.bar.tray.start(self.loop, self.env, self.managed_seat);
    // Without the only way to see kept notifications, leave the name to others.
    if (sections.shown(.notifications) and self.notifications.conn == null) {
        const external = if (self.preferences) |*prefs| prefs.notifications.daemon.len != 0 else false;
        self.notifications.connect(self.loop, self.env, external) catch |err|
            std.log.warn("native notification service unavailable: {t}", .{err});
    }
}

fn applyLook(self: *Host, old: *const loader.Config, now: *const loader.Config, look: ?theme_settings.ThemeUpdate, forced: bool) void {
    const pack_changed = forced or !packEql(old.theme_pack, now.theme_pack);
    const icons_changed = pack_changed or !textEql(old.compositor.icon_theme, now.compositor.icon_theme);
    const palette_changed = if (old.taskbar_theme) |before| (if (now.taskbar_theme) |after| !loader.themeEql(before, after) else true) else now.taskbar_theme != null;
    // A display change can replace a preview's preferences without their theme.
    // Its save is read again right after, and brings the theme then.
    const changed = self.config_reload.look_stale or icons_changed or palette_changed or !loader.themeEql(old.theme, now.theme) or
        old.compositor.dialog_button_order != now.compositor.dialog_button_order or
        old.compositor.text_field_focus_trace != now.compositor.text_field_focus_trace or
        !std.meta.eql(old.compositor.buttonUnderglow(), now.compositor.buttonUnderglow());
    if (look) |update| if (changed) update.apply() else update.deinit();
    self.config_reload.look_stale = look == null and changed;
    if (self.app) |*app| {
        const wallpaper_changed = pack_changed or !textEql(old.compositor.wallpaper, now.compositor.wallpaper);
        if (wallpaper_changed) app.worker.wallpaperChosen(.of(now));
        // New icons ask the worker to scan already.
        if (!(icons_changed and self.reloadIcons()) and wallpaper_changed) app.worker.requestRefresh();
        if (changed) app.themeChanged();
    }
    if (!changed) return;
    self.bar.dirty = true;
    native.desktop_repaint(self.server);
}

fn applyInput(self: *Host, old: *const loader.Config, now: *const loader.Config) void {
    const devices_changed = !config.input_device.eql(old.input_devices, now.input_devices);
    if (!devices_changed and loader.inputEql(old.input, now.input)) return;
    self.accel_profile = now.input.accel_profile;
    self.accel_curve = config.types.AccelCurve.init(now.input.accel_p1, now.input.accel_p2, now.input.accel_max_speed);
    // Both wait for buttons and keys to be up. A nested parent has its own.
    if (!self.managed_seat) return;
    self.pointer_refresh_pending = true;
    const before = session.cursorSelection(self.env, old);
    const after = session.cursorSelection(self.env, now);
    const cursor_changed = before.size != after.size or !textEql(before.name, after.name);
    if (cursor_changed) @import("native_cursor_theme.zig").retire(self, &self.config_reload.retired_cursors) catch return;
    if (cursor_changed or old.input.key_repeat_rate != now.input.key_repeat_rate or old.input.key_repeat_delay != now.input.key_repeat_delay or
        !config.keymap.namesEqual(old.input, now.input) or !textEql(old.input.xkb_labels, now.input.xkb_labels))
        self.keyboard_refresh_pending = true;
}

/// Keymap, key repeat and cursor, once no key is held (`step`).
pub fn refreshKeyboard(self: *Host) void {
    if (!native.desktop_refresh_keyboard(self.server)) return;
    self.keyboard_refresh_pending = false;
    retireCursors(&self.config_reload);
    // Labels are not part of the keymap clients get.
    self.refreshSources();
    self.bar.dirty = true;
}

fn retireCursors(state: *State) void {
    for (state.retired_cursors.items) |*theme| theme.deinit();
    state.retired_cursors.clearRetainingCapacity();
}

/// What the session itself put there (Xwayland's DISPLAY) stays; the region
/// and the cursor are worked out again from the inherited environment.
fn updateChildEnv(self: *Host) !void {
    const app = if (self.app) |*value| value else return;
    var current = try app.worker.cloneChildEnv();
    defer current.deinit();
    var next = try session.childEnvironment(self.env, &self.preferences.?, self.socket, self.managed_seat, self.app_scopes != null);
    errdefer next.deinit();
    inline for (.{ "DISPLAY", "XAUTHORITY" }) |name| {
        if (current.get(name)) |value| try next.put(name, value);
    }
    app.worker.updateChildEnv(next);
}

test {
    _ = contract;
}
