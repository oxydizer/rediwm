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
    submit(self, null, null, purpose == .theme, null, null) catch |err| {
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
    try submit(self, text, state.next(client), false, null, null);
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
    try submit(self, null, null, false, caller, null);
}

pub fn configLoaded(context: *anyopaque, seq: u64) protocol.ConfigLoadedEvent {
    const state = Host.from(context).config_reload.outcome;
    return .{ .seq = seq, .generation = state.generation, .failed = state.last_error != null, .error_name = state.last_error };
}

fn finished(self: *Host, result: anyerror!void) void {
    self.config_reload.outcome.loaded(result);
    if (self.ipc) |ipc| ipc.configLoaded();
}

const Caller = Ipc.Caller;
pub const Edit = union(enum) {
    night_light: @FieldType(protocol.Action, "set_night_light"),
    desktop_mode: loader.DesktopMode,
    window_gap: u32,
    floating_apps: []const []const u8,
    wallpaper: []const u8,
    theme_base: []const u8,
    accent: [4]f32,
    touch_mapping: struct { id: []const u8, output: ?[]const u8 },

    fn own(self: Edit, mem: std.mem.Allocator) !Edit {
        if (self == .wallpaper) return .{ .wallpaper = try mem.dupe(u8, self.wallpaper) };
        if (self == .theme_base) return .{ .theme_base = try mem.dupe(u8, self.theme_base) };
        if (self == .touch_mapping) return .{ .touch_mapping = .{
            .id = try mem.dupe(u8, self.touch_mapping.id),
            .output = if (self.touch_mapping.output) |name| try mem.dupe(u8, name) else null,
        } };
        if (self != .floating_apps) return self;
        const apps = try mem.alloc([]const u8, self.floating_apps.len);
        for (apps, self.floating_apps) |*dest, source| dest.* = try mem.dupe(u8, source);
        return .{ .floating_apps = apps };
    }

    fn save(self: Edit, io: std.Io, path: []const u8) !void {
        switch (self) {
            .night_light => |patch| try config.setting_save.saveNightLightPatch(a, io, path, patch.enabled, patch.temperature),
            .wallpaper, .theme_base, .accent, .touch_mapping => unreachable, // validate a whole candidate first
            inline else => |value, tag| try config.setting_save.saveCompositor(a, io, path, @tagName(tag), value),
        }
    }

    fn matches(self: Edit, loaded: *const loader.Config) bool {
        const prefs = loaded.compositor;
        return switch (self) {
            .night_light => |patch| (patch.enabled == null or patch.enabled.? == loaded.night_light.enabled) and
                (patch.temperature == null or patch.temperature.? == loaded.night_light.temperature),
            .desktop_mode => |mode| prefs.desktop_mode == mode,
            .window_gap => |gap| prefs.window_gap == gap,
            .wallpaper => |path| textEql(path, prefs.wallpaper),
            .theme_base => |id| textEql(id, loaded.theme_base) and loaded.theme_pack != null,
            .accent => |color| accentMatches(color, loaded.theme.accent),
            .touch_mapping => |mapping| blk: {
                const output = config.input_device.findOutput(loaded.input_devices, mapping.id);
                break :blk if (mapping.output) |name| output != null and textEql(name, output.?) else output == null;
            },
            .floating_apps => |apps| blk: {
                if (apps.len != prefs.floating_apps.len) break :blk false;
                for (apps, prefs.floating_apps) |one, two| if (!textEql(one, two)) break :blk false;
                break :blk true;
            },
        };
    }
};

fn accentMatches(requested: [4]f32, effective: [4]f32) bool {
    for (requested[0..3], effective[0..3]) |want, actual| {
        // The shared config writer serializes RGB channels to 8-bit values.
        if (@abs(@round(want * 255) / 255 - actual) > 0.000001) return false;
    }
    return @abs(requested[3] - effective[3]) <= 0.000001;
}

pub fn editForClient(self: *Host, caller: Caller, edit: Edit) !void {
    if (self.config_reload.path.len == 0) return error.Unavailable;
    try submit(self, null, null, false, caller, edit);
}

fn submit(self: *Host, text: ?[]const u8, ticket: ?u64, theme_changed: bool, caller: ?Caller, edit: ?Edit) !void {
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
        .caller = if (caller) |value| try value.own(mem) else null,
        .edit = if (edit) |value| try value.own(mem) else null,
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
    caller: ?Caller = null,
    edit: ?Edit = null,
    preview_revision: u64 = 0,
    result: anyerror!loader.Config = error.NotFinished,
    look: ?theme_settings.ThemeUpdate = null,

    /// Appearance changes are all-or-nothing on the config lane. Decode the
    /// requested image (including the same isolated foreign-file decoder as
    /// the desktop worker) and construct the effective palette before writing.
    /// Do not save then try to undo a malformed or unrenderable selection.
    fn prepareCheckedEdit(self: *Load, io: std.Io, edit: Edit) !loader.Config {
        const mem = self.arena.allocator();
        const original = try std.Io.Dir.cwd().readFileAlloc(io, self.path, mem, .limited(1 << 20));
        const candidate = switch (edit) {
            .theme_base => |id| blk: {
                _ = (try config.theme_pack.find(mem, io, self.env, self.path, id)) orelse return error.ThemeNotFound;
                break :blk try config.setting_save.withThemeBase(mem, original, id);
            },
            .wallpaper => |path| try config.setting_save.withCompositor(mem, original, "wallpaper", path),
            .accent => |color| try config.setting_save.withAccent(mem, original, color),
            .touch_mapping => |mapping| try config.setting_save.withTouchOutput(mem, original, mapping.id, mapping.output),
            else => unreachable,
        };
        var loaded = try loader.loadFromBytes(a, candidate, self.path, self.env, io);
        errdefer loaded.deinit();
        if (!edit.matches(&loaded)) return if (edit == .accent) error.AccentOverridden else error.PreferenceChanged;
        if (edit == .wallpaper) {
            const resolved = @import("wallpaper_selection.zig").resolve(mem, io, &loaded) catch return error.InvalidWallpaper;
            const stat = std.Io.Dir.cwd().statFile(io, resolved, .{}) catch return error.InvalidWallpaper;
            if (stat.kind != .file) return error.InvalidWallpaper;
            const image = @import("wallpaper_load.zig").decodeFile(a, io, resolved) catch return error.InvalidWallpaper;
            a.free(image.pixels);
        }
        const look = readLook(self.env, io, candidate) orelse return error.AppearanceUnavailable;
        errdefer look.deinit();
        if (edit == .accent and !accentMatches(edit.accent, look.value.accent)) return error.AccentOverridden;
        try config.setting_save.writeChecked(a, io, self.path, candidate, original);
        self.look = look;
        return loaded;
    }

    pub fn run(self: *Load, io: std.Io) void {
        // Native apps compare modification times: an upgraded theme has to
        // reach them without rewriting an identical config.
        if (self.theme_changed) std.Io.Dir.cwd().setTimestamps(io, self.path, .{ .modify_timestamp = .now }) catch |err|
            log.warn("could not signal a theme update: {t}", .{err});
        if (self.edit) |edit| {
            // Temporary edits share the ordered lane but never touch the file.
            if (edit == .night_light and !edit.night_light.persist) return;
            if (edit == .wallpaper or edit == .theme_base or edit == .accent or edit == .touch_mapping) {
                self.result = self.prepareCheckedEdit(io, edit);
                return;
            }
            edit.save(io, self.path) catch |err| {
                self.result = err;
                return;
            };
        }
        self.result = if (self.text) |text| loader.loadFromBytes(a, text, self.path, self.env, io) else loader.load(self.path, a, io, self.env);
        if (self.result) |_| self.look = readLook(self.env, io, self.text) else |_| {}
    }

    pub fn complete(self: *Load, host: *Host) void {
        const state = &host.config_reload;
        // Its place in the queue is free now.
        defer if (state.owed) request(host, .saved);
        // Classic reports a completed read (including a failed parse) as
        // Handled; the config_loaded event and status carry its outcome.
        defer if (self.edit == null) if (self.caller) |caller| if (host.ipc) |ipc| ipc.reply(caller, {});
        if (self.caller != null and host.session_locked) {
            if (self.edit != null) if (host.ipc) |ipc| ipc.reply(self.caller.?, error.SessionLocked);
            return;
        }
        if (self.edit) |edit| if (edit == .night_light and !edit.night_light.persist) {
            const prefs = if (host.preferences) |*value| value else {
                if (host.ipc) |ipc| ipc.reply(self.caller.?, error.Unavailable);
                return;
            };
            if (edit.night_light.enabled) |enabled| prefs.night_light.enabled = enabled;
            if (edit.night_light.temperature) |temperature| prefs.night_light.temperature = temperature;
            @import("native_night_light.zig").update(host);
            if (host.ipc) |ipc| ipc.reply(self.caller.?, {});
            return;
        };
        if (self.preview) |ticket| {
            if (!state.preview.shows(ticket)) return;
        } else if (!self.theme_changed and self.caller == null) {
            state.inflight = false;
            if (state.dirty) {
                state.dirty = false;
                return request(host, .saved);
            }
        }
        const loaded = self.result catch |err| {
            if (self.edit != null) if (self.caller) |caller| if (host.ipc) |ipc| ipc.reply(caller, err);
            if (self.preview != null and state.preview.failed()) {
                log.warn("ending a preview that cannot be read: {t}", .{err});
                return request(host, .saved);
            }
            if (self.preview == null) finished(host, err);
            return log.warn("keeping the previous config: {t}", .{err});
        };
        self.result = error.Transferred;
        const edit_matches = if (self.edit) |edit| edit.matches(&loaded) else true;
        if (self.caller != null) {
            state.preview.replaceSaved(self.preview_revision);
        } else state.preview.shown = self.preview;
        const look = self.look;
        self.look = null;
        apply(host, loaded, look, self.theme_changed);
        if (self.edit) |edit| {
            // A persistent mode command also replaces a temporary layout, even
            // if the saved mode did not change from its previous value.
            if (edit == .desktop_mode and edit_matches) host.requestNativeMode(edit.desktop_mode);
            // Reselecting the same wallpaper also reloads changed file bytes.
            if (edit == .wallpaper and edit_matches) if (host.app) |*app| app.worker.requestRefresh();
            native.desktop_repaint(host.server);
        }
        if (self.preview == null) finished(host, {});
        const mode_applied = if (self.edit) |edit| edit != .desktop_mode or live.effectiveMode(host) == edit.desktop_mode else true;
        if (self.edit != null) if (self.caller) |caller| if (host.ipc) |ipc| ipc.reply(caller, if (edit_matches and mode_applied) {} else error.PreferenceChanged);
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
    const settled_camera = @import("native_canvas.zig").retireNavigation(self.server);
    self.preferences = loaded;
    const now = &self.preferences.?;
    @import("camera.zig").configureZoom(now.compositor);
    if (settled_camera) native.desktop_repaint(self.server);
    state.saved_mode = now.compositor.desktop_mode;
    const effective = live.effectiveMode(self);
    if (state.saved_mode != had_mode) {
        self.requestNativeMode(state.saved_mode);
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
    if (old.compositor.windowGap() != now.compositor.windowGap() or
        old.compositor.scroll_center != now.compositor.scroll_center or
        old.compositor.scroll_column_width != now.compositor.scroll_column_width) native.desktop_repaint(self.server);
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
    self.screen_off.update(self);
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
        if (icons_changed) self.reloadIcons();
        if (forced or !textEql(old.compositor.wallpaper, now.compositor.wallpaper))
            app.worker.requestRefresh();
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
    if (cursor_changed) {
        @import("native_cursor_theme.zig").retire(self, &self.config_reload.retired_cursors) catch return;
        if (self.cursor_request) |name| a.free(name);
        self.cursor_request = null;
        self.cursor_request_size = 0;
    }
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
pub fn updateChildEnv(self: *Host) !void {
    const app = if (self.app) |*value| value else return;
    var current = try app.worker.cloneChildEnv();
    defer current.deinit();
    const prefs = &self.preferences.?;
    const cursor = @import("native_cursor_theme.zig").loaded(self);
    var next = try session.childEnvironmentUsing(self.env, prefs, self.socket, self.managed_seat, self.app_scopes != null, cursor);
    errdefer next.deinit();
    inline for (.{ "DISPLAY", "XAUTHORITY" }) |name| {
        if (current.get(name)) |value| try next.put(name, value);
    }
    app.worker.updateChildEnv(next);
}

test {
    _ = contract;
}
