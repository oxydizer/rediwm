//! Semantic shell IPC uses the real native widgets and worker, never
//! simulated input or a synthetic settings/launcher state.
const std = @import("std");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const c = @import("native_scene");
const native = @import("c_native");
const Caller = @import("ipc/native_server.zig").Caller;

pub fn configStatus(host: *Host) p.Response {
    const state = &host.config_reload;
    return .{ .ok = .{ .config_status = .{
        .config_path = if (state.path.len == 0) null else state.path,
        .generation = state.generation,
        .theme_path = host.env.getPosix("REDIWM_THEME"),
        .keybinds_count = if (host.preferences) |prefs| prefs.keybinds.len else 0,
        .last_reload_result = if (state.last_reload_error == null) "ok" else "failed",
        .last_reload_error = state.last_reload_error,
    } } };
}

fn settingsSurface(surface: *c.struct_surface) bool {
    if (!@import("native_seat_windows.zig").presentAny(surface) or surface.app_id == null) return false;
    const id = std.mem.span(surface.app_id);
    return std.mem.eql(u8, id, "rediwm-settings") or std.mem.eql(u8, id, "rediwm-welcome");
}

/// The real external Settings window is an ordinary client, not a taskbar
/// popup. Report its committed client bounds, never a guessed widget tree.
pub fn settingsPanel(host: *Host) ?p.PanelStateData {
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    var surfaces = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (surfaces.next()) |surface| {
        if (!settingsSurface(surface)) continue;
        const bounds = @import("native_canvas.zig").displayBox(surface, c.window_bounds(surface));
        return .{
            .state = if (surface.minimized) "minimized" else "open",
            .is_settled = @import("native_ipc.zig").geometrySettled(scene, surface),
            .box = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height },
        };
    }
    return null;
}

fn settingsOpen(host: *Host) bool {
    if (host.bar.settings.open) return true;
    return settingsPanel(host) != null;
}

pub fn matches(host: *Host, condition: p.WaitCondition) ?bool {
    return switch (condition) {
        .menu_opened => host.bar.start.open,
        .menu_closed => !host.bar.start.open,
        .power_menu_opened => host.bar.power_menu.open,
        .power_menu_closed => !host.bar.power_menu.open,
        .control_center_opened => settingsOpen(host),
        .control_center_closed => !settingsOpen(host),
        .catalog_published => if (host.app) |app| app.catalog_ready else false,
        else => null,
    };
}

fn openSettings(host: *Host, page: ?p.SettingsPage) !void {
    if (host.bar.settings_app != null) {
        try @import("native_settings.zig").openChecked(host, if (page) |value| @tagName(value) else null);
        host.bar.dismiss();
    } else {
        const embedded = if (page) |value|
            std.meta.stringToEnum(@import("taskbar/native_settings.zig").Page, @tagName(value)) orelse return error.Unsupported
        else if (host.bar.settings.open) return else .general;
        host.bar.openSettings(embedded);
    }
}

pub fn action(context: *anyopaque, caller: Caller, request: p.Action) !?void {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
    if (request == .reload_config) {
        try @import("native_config_reload.zig").requestClient(host, caller);
        return null;
    }
    _ = try @import("native_ipc.zig").windowEpoch(host);
    if (!@import("native_seat_windows.zig").ipcReady(scene.seat.?)) return error.Busy;
    if (request == .set_cursor_theme) {
        try @import("native_cursor_theme.zig").apply(host, request.set_cursor_theme);
        return {};
    }
    const config_reload = @import("native_config_reload.zig");
    const edit: ?config_reload.Edit = switch (request) {
        .theme_apply => |args| if (@import("config").theme_pack.validId(args.id)) .{ .theme_base = args.id } else return error.ThemeNotFound,
        .set_wallpaper => |args| blk: {
            if (!args.persist) return error.Unsupported;
            if (args.path.len > 4096 or std.mem.indexOfScalar(u8, args.path, 0) != null) return error.InvalidWallpaper;
            if (host.app == null) return error.Unavailable;
            break :blk .{ .wallpaper = args.path };
        },
        .set_accent_color => |args| blk: {
            if (!args.persist) return error.Unsupported;
            for (args.color) |component| if (!std.math.isFinite(component) or component < 0 or component > 1) return error.InvalidColor;
            break :blk .{ .accent = args.color };
        },
        .set_touch_mapping => |args| blk: {
            const a = std.heap.c_allocator;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var state: @import("ipc/protocol_settings.zig").State = .{};
            try @import("native_settings.zig").devices(host, arena.allocator(), &state);
            var found = false;
            for (state.touchscreens) |screen| {
                const id = screen.persistent_id orelse continue;
                if (!std.mem.eql(u8, id, args.id)) continue;
                if (found) return error.AmbiguousTouchIdentity;
                found = true;
            }
            if (!found) return error.UnknownTouchscreen;
            const output: ?[]const u8 = if (std.mem.eql(u8, args.output, "auto")) null else args.output;
            if (output) |name| if (!@import("config").input_device.validOutput(name)) return error.InvalidValue;
            break :blk .{ .touch_mapping = .{ .id = args.id, .output = output } };
        },
        .set_desktop_mode => |args| blk: {
            if (!args.persist or (args.mode == .canvas and !native.desktop_canvas_available(host.server)) or (args.mode == .scrolling and !native.desktop_layout_scroll_available(host.server))) return error.Unsupported;
            break :blk .{ .desktop_mode = args.mode };
        },
        .set_window_gap => |args| blk: {
            if (!args.persist or args.gap > 512) return error.InvalidGap;
            break :blk .{ .window_gap = args.gap };
        },
        .set_floating_apps => |args| if (args.persist) .{ .floating_apps = args.apps } else return error.Unsupported,
        else => null,
    };
    if (edit) |change| {
        try config_reload.editForClient(host, caller, change);
        return null;
    }
    const app = if (host.app) |*value| value else return error.Unavailable;
    switch (request) {
        .open_start_menu => {
            if (!host.bar.visible) return error.Unavailable;
            if (!host.bar.start.open) {
                host.bar.dismiss();
                host.bar.start.show(app);
                if (!host.bar.start.open) return error.Unavailable;
            }
        },
        .open_power_menu => {
            if (!host.bar.visible) return error.Unavailable;
            if (!host.bar.power_menu.open) host.bar.openPower();
        },
        .open_control_center => |args| try openSettings(host, args.page),
        .open_appearance => try openSettings(host, .appearance),
        .close_panel => |args| {
            const panel = std.meta.stringToEnum(enum { start_menu, control_center, power_menu }, args.panel) orelse return error.UnknownPanel;
            switch (panel) {
                .start_menu => if (host.bar.start.open) host.bar.dismiss(),
                .power_menu => if (host.bar.power_menu.open) host.bar.dismiss(),
                .control_center => {
                    if (host.bar.settings.open) host.bar.dismiss();
                    var surfaces = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
                    while (surfaces.next()) |surface| if (settingsSurface(surface)) c.window_close(surface);
                },
            }
        },
        .launch_app => |args| {
            if (args.uris.len != 0) return error.Unsupported;
            if (!app.catalog_ready) return error.Unavailable;
            const entry = for (app.catalog) |item| {
                if (std.mem.eql(u8, item.id, args.desktop_id)) break item;
            } else return error.UnknownDesktopId;
            const token = app.beginLaunch();
            if (!app.worker.launchCatalog(entry.desktop_file_path, entry.id, token)) {
                app.endLaunch();
                return error.Unavailable;
            }
            return {};
        },
        else => return error.Unsupported,
    }
    host.text_paste.cancel();
    host.keys.reset();
    host.bar.layoutMenu();
    host.bar.dirty = true;
    _ = host.keys.syncMenu();
    native.desktop_repaint(host.server);
    if (host.ipc) |ipc| ipc.shellChanged();
    return {};
}
