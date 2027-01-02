//! What the pages call `cc.server`: Settings' own copy of the config and its
//! own service clients, plus `state`, the last answer about what only the
//! compositor knows (`compositor_link.zig`).
//!
//! Settings saves to the config file with the same functions as before, and
//! the compositor's config watcher applies it. Here a finished save only
//! updates `config`, so the page shows it before the file is read again.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const loader = @import("config").loader;
const ui = @import("ui");
const i18n = @import("i18n");
const gpa = @import("memory").gpa;
const ControlCenter = @import("ControlCenter.zig");
const state_types = @import("../ipc/protocol_settings.zig");
const Link = @import("compositor_link.zig");
const Page = @import("search_index.zig").Page;
const applications = @import("../start_menu/applications.zig");
const IconService = @import("../icon_service.zig").IconService;
const IconLookup = @import("../icon_service.zig").Lookup;
const icon_theme = @import("../icon_theme.zig");
const AudioManager = @import("../audio/pipewire.zig").AudioManager;
const Bluetooth = @import("../bluetooth.zig").Manager;
const Network = @import("../network/manager.zig").Manager;
const InputSources = @import("../input_sources.zig").Manager;
const proxy_mod = @import("../network/proxy.zig");
const log = std.log.scoped(.settings);
const Host = @This();

/// `wl_server.getEventLoop()`, as the shared service clients spell it.
const Loop = struct {
    loop: *wl.EventLoop,

    pub fn getEventLoop(self: Loop) *wl.EventLoop {
        return self.loop;
    }
};

io: std.Io,
environ: std.process.Environ,
wl_server: Loop,
config: loader.Config,
/// The file's desktop mode; `config` has the one in effect.
saved_mode: loader.DesktopMode = .canvas,
config_disk: ?*@import("../config_runtime/disk.zig").Disk = null,
config_watcher: ?@import("../config_runtime/watcher.zig").ConfigWatcher = null,
config_watch_inflight: bool = false,
config_watch_dirty: bool = false,
config_generation: u64 = 1,
theme_job: ?*@import("../config_runtime/theme_job.zig").Job = null,
input: struct { open_control_center: ?*ControlCenter = null } = .{},
/// The session is locked: no secrets stay on screen or in memory.
locker: ?void = null,
link: Link = .{},
/// The compositor's answer, in `link`'s arena. Defaults until it arrives.
state: state_types.State = .{},
audio: ?*AudioManager = null,
audio_wake: ?c_int = null,
network: ?*Network = null,
bluetooth: ?*Bluetooth = null,
systemd_client: ?*@import("../systemd.zig").Client = null,
input_sources: ?*InputSources = null,
start_menu_catalog: *applications.Catalog,
icon_service: ?*IconService = null,
icon_theme_cfg: icon_theme.Config,
proxy: proxy_mod.Config = .{},
proxy_loaded: bool = false,
proxy_available: bool = false,
/// Readable when a proxy is stored; made with the first one.
proxy_wake: ?c_int = null,
proxy_saving: bool = false,
/// Applied while another one was being stored.
proxy_next: ?ProxyChange = null,

const ProxyChange = struct { config: proxy_mod.Config, applied: u64 };

pub fn create(io: std.Io, environ: std.process.Environ) !*Host {
    const loop = try wl.EventLoop.create();
    errdefer loop.destroy();
    var config = loader.loadDefault(gpa, io, environ) catch |err| blk: {
        log.warn("config load failed: {}, using defaults", .{err});
        break :blk try loader.default(gpa);
    };
    errdefer config.deinit();
    const catalog = try applications.Catalog.init(gpa, io, environ, true, i18n.resolve(config.region.language, environ));
    errdefer catalog.deinit();
    const server = try gpa.create(Host);
    errdefer gpa.destroy(server);
    server.* = .{
        .io = io,
        .environ = environ,
        .wl_server = .{ .loop = loop },
        .config = config,
        .start_menu_catalog = catalog,
        // Kept for the life of the process.
        .icon_theme_cfg = try icon_theme.resolveConfig(std.heap.c_allocator, environ),
    };
    server.saved_mode = server.config.compositor.desktop_mode;
    applyGlobals(server);
    server.config_disk = try @import("../config_runtime/disk.zig").Disk.create(server);
    if (server.config.path.len > 0) server.config_watcher = @import("../config_runtime/watcher.zig").init(server.config.path, server) catch null;
    // The first frame shows the displays and devices, not an empty page.
    server.link.connect(server);
    server.icon_service = IconService.create(gpa, server.icon_theme_cfg, io) catch null;
    if (server.icon_service) |service| _ = loop.addFd(*Host, service.wakeFd(), .{ .readable = true }, iconsReady, server) catch null;
    @import("../config_runtime/theme_pack.zig").configureIcons(server);
    _ = loop.addFd(*Host, catalog.wakeFd(), .{ .readable = true }, catalogReady, server) catch null;
    catalog.attachWatch(loop);
    server.startAudio();
    server.network = Network.create(.{
        .loop = loop,
        .env = environ,
        .context = server,
        .presenceChanged = networkPresence,
        .offlineChanged = networkOffline,
        .refresh = networkRefresh,
        .interested = networkInterested,
    }) catch null;
    server.input_sources = InputSources.create(server) catch null;
    if (server.input_sources) |sources| sources.startServices();
    return server;
}

fn networkPresence(ctx: *anyopaque, _: @import("config").taskbar_items.Presence) void {
    const server: *Host = @ptrCast(@alignCast(ctx));
    server.settingsChanged();
}
fn networkOffline(_: *anyopaque, _: bool) void {}
fn networkRefresh(ctx: *anyopaque) void {
    const server: *Host = @ptrCast(@alignCast(ctx));
    if (server.settingsShows(.network)) server.settingsChanged();
}
fn networkInterested(ctx: *anyopaque) bool {
    const server: *Host = @ptrCast(@alignCast(ctx));
    return server.settingsShows(.network);
}

pub fn destroy(server: *Host) void {
    @import("folder_picker.zig").cancel();
    if (server.theme_job) |job| job.deinit();
    if (server.input_sources) |sources| sources.deinit();
    if (server.systemd_client) |client| client.destroy();
    if (server.bluetooth) |manager| manager.destroy();
    if (server.network) |manager| manager.destroy();
    if (server.audio) |manager| manager.deinit();
    if (server.audio_wake) |fd| _ = std.posix.system.close(fd);
    // A write that is still going on signals it; the process ends anyway.
    if (!server.proxy_saving) if (server.proxy_wake) |fd| {
        _ = std.posix.system.close(fd);
    };
    if (server.icon_service) |service| service.deinit();
    server.start_menu_catalog.deinit();
    server.link.deinit();
    if (server.config_watcher) |*watcher| watcher.deinit(gpa);
    // Saves still queued are written before this returns.
    if (server.config_disk) |disk| disk.destroy();
    server.config.deinit();
    server.wl_server.loop.destroy();
    gpa.destroy(server);
}

fn startAudio(server: *Host) void {
    const launch = @import("../session/launch_policy.zig");
    const live = launch.isTruthy(server.environ.getPosix("REDIWM_LOGIN_SESSION")) and
        launch.isTruthy(server.environ.getPosix("REDIWM_SESSION_PRIMARY"));
    if (launch.fixtureDisablesAudio(server.environ, live)) return;
    const fd = platform.wake.create() orelse return;
    // The bass filter belongs to the compositor, which outlives this window.
    const manager = AudioManager.createAsync(gpa, false) catch {
        _ = std.posix.system.close(fd);
        return;
    };
    manager.setWakeFd(fd);
    server.audio = manager;
    server.audio_wake = fd;
    _ = server.wl_server.loop.addFd(*Host, fd, .{ .readable = true }, audioChanged, server) catch null;
}

fn audioChanged(fd: c_int, _: wl.EventMask, server: *Host) c_int {
    var buf: [8]u8 = undefined;
    _ = std.posix.system.read(fd, &buf, buf.len);
    if (server.input.open_control_center) |cc| if (cc.page == .general or cc.page == .audio) cc.refresh();
    return 0;
}

fn iconsReady(_: c_int, _: wl.EventMask, server: *Host) c_int {
    const service = server.icon_service orelse return 0;
    service.drainCompletions();
    if (server.input.open_control_center) |cc| @import("sections/appearance.zig").iconsReady(&cc.appearance);
    return 0;
}

fn catalogReady(_: c_int, _: wl.EventMask, server: *Host) c_int {
    if (!server.start_menu_catalog.drainCompletions()) return 0;
    if (server.icon_service) |service| service.refreshInstalled();
    server.settingsChanged();
    return 0;
}

pub fn iconLookup(server: *Host, name: []const u8, size_px: i32) IconLookup {
    const service = server.icon_service orelse return .missing;
    return service.request(name, size_px);
}

pub fn getSystemd(server: *Host) !*@import("../systemd.zig").Client {
    if (server.systemd_client) |client| return client;
    server.systemd_client = try @import("../systemd.zig").Client.create(.of(server));
    return server.systemd_client.?;
}

pub fn cursorThemeName(server: *const Host) []const u8 {
    return if (server.state.cursor_theme.len > 0) server.state.cursor_theme else server.config.input.cursor_theme;
}

pub fn hyprcursorThemeName(server: *const Host) []const u8 {
    if (!server.state.hyprcursor_available) return "";
    return if (server.link.connected()) server.state.hyprcursor_theme else server.config.input.hyprcursor_theme;
}

/// Queued behind the saves of a finished drag, so the desktop goes from the
/// previewed value to the saved one without showing the old one between.
pub fn endPreviewAfterSaves(server: *Host) void {
    const End = struct {
        pub fn run(_: *@This(), _: std.Io) void {}
        pub fn complete(_: *@This(), owner: *Host) void {
            owner.link.act(.end_preview, null);
        }
        pub fn deinit(_: *@This()) void {}
    };
    const disk = server.config_disk orelse return;
    disk.submit(End, .{}) catch server.link.act(.end_preview, null);
}

pub fn themeMessage(server: *Host, message: []const u8) void {
    const cc = server.input.open_control_center orelse return;
    cc.appearance.theme_message = std.fmt.bufPrint(&cc.appearance.theme_message_buf, "{s}", .{message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len]}) catch "Theme operation failed.";
    cc.refresh();
}

pub fn themeJobEnded(server: *Host, message: []const u8) void {
    const cc = server.input.open_control_center orelse return;
    // Asking again with "replace" still needs the path.
    if (std.mem.indexOf(u8, message, "AlreadyInstalled") == null) {
        if (cc.appearance.theme_pending_path) |path| gpa.free(path);
        cc.appearance.theme_pending_path = null;
    }
    server.themeMessage(message);
}

pub fn themeFailed(server: *Host, err: anyerror) void {
    @import("sections/appearance_themes.zig").themeFailure(server, err);
}

/// The system proxy, read from GSettings the first time it is needed.
pub fn systemProxy(server: *Host) *proxy_mod.Config {
    if (!server.proxy_loaded) {
        server.proxy_loaded = true;
        if (@import("../settings_bridge.zig").read(server.io)) |config| {
            server.proxy = config;
            server.proxy_available = true;
        }
    }
    return &server.proxy;
}

/// Stores one at a time, so the last one applied is the one that stays. The
/// compositor hears of it afterwards: what it read before would be the old one.
pub fn saveProxy(server: *Host, config: proxy_mod.Config) void {
    server.proxy = config;
    const change: ProxyChange = .{ .config = config, .applied = platform.clock.monotonicNs() };
    if (server.proxy_saving) server.proxy_next = change else server.startProxy(change);
}

fn startProxy(server: *Host, change: ProxyChange) void {
    server.storeProxy(change) catch |err| {
        log.warn("could not store the system proxy: {t}", .{err});
        server.proxyDone(false);
    };
}

fn storeProxy(server: *Host, change: ProxyChange) !void {
    if (server.proxy_wake == null) {
        const fd = platform.wake.create() orelse return error.NoWakeDescriptor;
        errdefer _ = std.posix.system.close(fd);
        _ = try server.wl_server.loop.addFd(*Host, fd, .{ .readable = true }, proxyStored, server);
        server.proxy_wake = fd;
    }
    try @import("../settings_bridge.zig").writeAsync(change.config, change.applied, server.proxy_wake.?);
    server.proxy_saving = true;
}

fn proxyStored(fd: c_int, _: wl.EventMask, server: *Host) c_int {
    platform.wake.drain(fd);
    server.proxy_saving = false;
    const stored = @import("../settings_bridge.zig").stored();
    // After a failure too: only what is saved now counts, and that is read.
    server.link.act(.proxy_changed, null);
    if (server.proxy_next) |change| {
        server.proxy_next = null;
        server.startProxy(change);
    } else server.proxyDone(stored);
    return 0;
}

fn proxyDone(server: *Host, stored: bool) void {
    // The page has what was typed. One opened later shows what is saved.
    if (!stored) server.proxy_loaded = false;
    if (server.input.open_control_center) |cc| @import("sections/network_proxy.zig").saved(cc, stored);
}

/// Something a page shows changed: a service, the config or the compositor.
pub fn settingsChanged(server: *Host) void {
    if (server.input.open_control_center) |cc| cc.refresh();
}

pub fn settingsShows(server: *const Host, page: Page) bool {
    const cc = server.input.open_control_center orelse return false;
    return cc.showingPage(page) and !cc.window.suspended;
}

/// After the window is gone: a change can take several steps (a cursor theme
/// loads in the compositor before it is saved), and closing must not drop the
/// later ones. Bounded, so a stopped compositor cannot keep this process.
pub fn finishSaves(server: *Host) void {
    const io = server.io;
    const started = std.Io.Clock.awake.now(io);
    // A helper that is still storing a proxy must not outlive this: nobody
    // would tell the compositor about it.
    const limit: i64 = if (server.proxy_saving) 1000 * (@import("../settings_bridge.zig").save_seconds + 1) else 5000;
    while (true) {
        server.wl_server.loop.dispatch(0) catch return;
        server.wl_server.loop.dispatchIdle();
        if (server.idle() and server.theme_job == null) return;
        if (started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() > limit) return log.warn("closed with a change still pending", .{});
        server.wl_server.loop.dispatch(20) catch return;
    }
}

/// Nothing is being saved and no answer from the compositor is due.
pub fn idle(server: *const Host) bool {
    if (server.proxy_saving) return false;
    const disk = server.config_disk orelse return server.link.idle();
    return disk.idle() and server.link.idle();
}

pub fn findOutput(server: *const Host, name: []const u8) ?*const state_types.Output {
    for (server.state.outputs) |*output| if (std.mem.eql(u8, output.name, name)) return output;
    return null;
}

/// Workspace `id`, counting from 1.
pub fn workspace(server: *const Host, id: u8) state_types.Workspace {
    const items = server.state.workspaces.items;
    return if (id == 0 or id > items.len) .{} else items[id - 1];
}

/// Pages show and edit the mode in effect, which may be a temporary one.
pub fn followMode(server: *Host) void {
    server.config.compositor.desktop_mode = server.state.temporary_mode orelse server.saved_mode;
}

/// What the shared UI code reads from the config.
fn applyGlobals(server: *const Host) void {
    const loaded = &server.config;
    const theme = ui.theme;
    ui.shell_icons.configure(server.io, if (loaded.theme_pack) |pack| pack.root else "");
    theme.global = loaded.theme;
    theme.button_underglow = loaded.compositor.buttonUnderglow();
    theme.taskbar_override = if (loaded.taskbar_theme) |chosen| theme.taskbarTokens(chosen) else null;
    ui.text.setFontPreferences(theme.global.font, theme.global.mono_font, theme.global.font_rendering);
    ui.widgets.dialog_footer.preferred = loaded.compositor.dialog_button_order;
    ui.anim.applySettings(loaded.animations);
    ui.wheel.accel = loader.wheelAccel(loaded.input);
    ui.input.caret_config = .{
        .blink_ms = loaded.input.caret_blink_ms,
        .blink_timeout_s = loaded.input.caret_blink_timeout,
        .motion_ms = loaded.input.caret_motion_ms,
    };
}

/// A new config, read after a save or an outside edit.
pub fn applyConfig(server: *Host, loaded: loader.Config) void {
    var old = server.config;
    server.config = loaded;
    server.saved_mode = loaded.compositor.desktop_mode;
    server.followMode();
    server.config_generation += 1;
    applyGlobals(server);
    if (!std.mem.eql(u8, old.region.language, loaded.region.language)) {
        if (i18n.setLanguage(i18n.chosen(loaded.region.language, server.environ), &ui.text.canDraw)) ui.text.languageChanged();
        server.start_menu_catalog.setLocale(i18n.resolve(loaded.region.language, server.environ)) catch {};
    }
    const pack_changed = !std.mem.eql(u8, if (old.theme_pack) |pack| pack.root else "", if (loaded.theme_pack) |pack| pack.root else "") or
        !std.mem.eql(u8, old.theme_base, loaded.theme_base);
    if (pack_changed or !std.mem.eql(u8, old.compositor.icon_theme, loaded.compositor.icon_theme))
        @import("../config_runtime/theme_pack.zig").configureIcons(server);
    if (server.input_sources) |sources| {
        const config = @import("config");
        if (!config.keymap.namesEqual(old.input, loaded.input) or !std.mem.eql(u8, old.input.xkb_labels, loaded.input.xkb_labels)) sources.reload();
    }
    // The binding being recorded may be gone from the new file.
    if (server.input.open_control_center) |cc| if (!cc.shortcuts.binding_save_pending) cc.shortcuts.cancel();
    // The open page was built from `old` and is rebuilt on its next frame.
    if (server.input.open_control_center) |cc| cc.retireConfig(&old) else old.deinit();
}
