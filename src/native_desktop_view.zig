//! Desktop painting, input and worker wakeups.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const kit = @import("app_kit");
const config = @import("config");
const wl = kit.wayland.server.wl;
const desktop = @import("desktop/app.zig");
const watcher = @import("desktop/watcher.zig");
const desktop_host = @import("desktop/host.zig");
const a = std.heap.c_allocator;
const Host = @import("native_desktop.zig").Host;
const Keys = @import("native_desktop_keyboard.zig").Keys;
const from = Host.from;
const notificationChanged = Host.notificationChanged;

pub fn startIcons(self: *Host) !void {
    const service = try @import("icon_service.zig").IconService.create(a, try iconConfig(self), self.io);
    errdefer service.deinit();
    self.icon_wake = try self.loop.addFd(*Host, service.wakeFd(), .{ .readable = true }, iconReady, self);
    self.icon_service = service;
    self.bar.attachIcons(service);
}

fn iconConfig(self: *Host) !@import("icon_theme.zig").Config {
    var cfg = try @import("icon_theme.zig").resolveConfig(self.icon_arena.allocator(), self.env);
    if (self.preferences) |*prefs| {
        if (prefs.compositor.icon_theme.len != 0) cfg.theme_name = prefs.compositor.icon_theme;
        if (prefs.theme_pack) |pack| {
            cfg.override_root = pack.root;
            if (pack.icon_theme.len != 0) cfg.theme_name = pack.icon_theme;
        }
    }
    // The service keeps the names; the preferences can be replaced.
    cfg.theme_name = try self.icon_arena.allocator().dupe(u8, cfg.theme_name);
    cfg.override_root = try self.icon_arena.allocator().dupe(u8, cfg.override_root);
    return cfg;
}

/// Another icon theme or pack, for the taskbar and the desktop's own icons.
/// Whether the desktop's worker was asked to scan.
pub fn reloadIcons(self: *Host) bool {
    const service = self.icon_service orelse return false;
    var cfg = iconConfig(self) catch return false;
    cfg.generation = service.cfg.generation + 1;
    service.reconfigure(cfg) catch |err| {
        std.log.warn("icon theme: {t}", .{err});
        return false;
    };
    const app = if (self.app) |*value| value else return false;
    app.worker.updateTheme(service.cfg);
    return true;
}

pub fn iconReady(_: c_int, _: wl.EventMask, self: *Host) c_int {
    const service = self.icon_service orelse return 0;
    service.drainCompletions();
    if (self.switcher_icon_pending) {
        self.switcher_icon_pending = false;
        native.desktop_switcher_icon_ready(self.server);
    }
    self.bar.dirty = true;
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    return 0;
}

pub fn stopIcons(self: *Host) void {
    if (self.icon_wake) |source| source.remove();
    self.icon_wake = null;
    if (self.icon_service) |service| service.deinit();
    self.icon_service = null;
    self.icon_arena.deinit();
}

pub fn step(context: ?*anyopaque, width: c_int, height: c_int, wake: bool, delay: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    const app = &self.app.?;
    self.screenshot.retireIdle();
    if (self.pointer_refresh_pending and native.desktop_refresh_pointer_settings(self.server)) {
        self.pointer_refresh_pending = false;
        notificationChanged(self);
    }
    if (self.keyboard_refresh_pending) @import("native_config_reload.zig").refreshKeyboard(self);
    if (wake) {
        watcher.Worker.drain(app.worker.wake_main);
        desktop_host.takeChildren(app.worker, self, self.loop);
        if (@import("native_options").test_input) {
            var receipts: [8]watcher.FixtureLaunch = undefined;
            const completed = app.worker.takeFixtureLaunches(&receipts);
            if (completed.len != 0) {
                if (@import("native_ipc.zig").launchEpoch(self)) |current| {
                    self.fixture_launches.cancelStale(app.worker, current);
                    for (completed) |receipt| _ = self.fixture_launches.complete(current, receipt.token, receipt.accepted);
                } else |_| self.fixture_launches.cancelStale(app.worker, null);
                if (self.ipc) |ipc| ipc.windowsChanged();
            }
        }
        if (self.file_paste_pending and app.worker.drop_done.load(.acquire))
            self.file_paste_pending = false;
    }
    _ = self.keys.syncMenu();
    Keys.keyboard.repeatDue(&self.keys);
    if (app.geometry.w != width or app.geometry.h != height) {
        app.refreshBottom();
        app.resize(width, height);
    }
    const revision = app.wallpaper_revision;
    const wallpaper_told = app.wallpaper_status_revision;
    const catalog_published = app.catalog_published;
    app.sync();
    if (@import("native_options").test_waits and catalog_published != app.catalog_published)
        if (self.ipc) |ipc| ipc.windowsChanged();
    const catalog_changed = self.bar.updateCatalog(app.catalog);
    if (revision != app.wallpaper_revision) app.invalidate();
    if (wallpaper_told != app.wallpaper_status_revision) @import("native_settings.zig").changed(self);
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

pub fn paint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    return from(context).paintLayer(pixels);
}

pub fn menuPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    const self = from(context);
    const painted = self.bar.menuPaint(pixels);
    if (painted and @import("native_options").test_waits) self.test_menu_painted = @import("native_menu_wait.zig").current(&self.bar);
    return painted;
}

pub fn menuPaintPhysical(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
    const self = from(context);
    const painted = self.bar.menuPaintPhysical(pixels, width, height, scale);
    if (painted and @import("native_options").test_waits) self.test_menu_painted = @import("native_menu_wait.zig").current(&self.bar);
    return painted;
}

pub fn paintLayer(self: *Host, pixels: [*c]u32) bool {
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
    if (@import("native_options").test_waits)
        self.wallpaper_receipt.paint(if (app.wallpaper != null and !app.separate_wallpaper) app.wallpaper_revision else null);
    app.presented();
    // Start's usual lazy catalog path remains unchanged for normal sessions.
    // Private readiness fixtures need a scan before opening Start, so submit
    // the same worker command once, after the first actual desktop paint.
    if (@import("native_options").test_waits and @import("native_options").test_input and
        !self.test_catalog_requested and !app.catalog_published and @import("native_test_motion.zig").isolatedFixture(self))
        self.test_catalog_requested = app.worker.requestCatalog();
    if (app.wallpaper != null) self.startup.reached(.wallpaper);
    return true;
}

pub fn motion(context: ?*anyopaque, x: f64, y: f64, inside: bool) callconv(.c) void {
    const app = &from(context).app.?;
    if (inside) app.motion(x, y) else app.leave();
}

pub fn button(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) void {
    const self = from(context);
    if (pressed) self.text_paste.cancel();
    self.app.?.button(code, pressed);
}

pub fn keymap(context: ?*anyopaque, fd: c_int, size: u32) callconv(.c) void {
    const self = from(context);
    const keys = &self.keys;
    keys.reset();
    if (keys.xkb_state) |state| c.xkb_state_unref(state);
    keys.xkb_state = null;
    if (fd >= 0) Keys.keyboard.loadKeymap(keys, fd, size);
    self.refreshSources();
}

/// The input sources of the current keymap, with their configured labels.
pub fn refreshSources(self: *Host) void {
    const keys = &self.keys;
    const input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
    var configured = config.input_sources.split(input);
    if (configured.len == 0 and self.managed_seat) configured = config.input_sources.split(.{
        .xkb_layout = self.env.getPosix("XKB_DEFAULT_LAYOUT") orelse "us",
        .xkb_variant = self.env.getPosix("XKB_DEFAULT_VARIANT") orelse "",
    });
    self.sources.setKeymap(if (keys.xkb_state) |state| c.xkb_state_get_keymap(state) else null, self.managed_seat, configured);
    // A new list forgets the active layout, and the keyboard tells it only with
    // its next modifier.
    if (keys.xkb_state) |state| self.sources.observe(c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE));
}

pub fn modifiers(context: ?*anyopaque, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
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

pub fn repeatInfo(context: ?*anyopaque, rate: c_int, delay: c_int) callconv(.c) void {
    from(context).keys.key_repeat.setInfo(rate, delay);
}
