//! Semantic shell IPC uses the real native widgets and worker, never
//! simulated input or a synthetic settings/launcher state.
const std = @import("std");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const c = @import("native_scene");
const native = @import("c_native");
const Caller = @import("ipc/native_server.zig").Caller;

fn settingsOpen(host: *Host) bool {
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    return host.bar.settings.open or @import("native_ipc.zig").settingsWindow(scene) != null;
}

pub fn matches(host: *Host, condition: p.WaitCondition) ?bool {
    return switch (condition) {
        .menu_opened => host.bar.start.open,
        .menu_closed => !host.bar.start.open,
        .power_menu_opened => host.bar.power_menu.open,
        .power_menu_closed => !host.bar.power_menu.open,
        .control_center_opened => settingsOpen(host),
        .control_center_closed => !settingsOpen(host),
        .catalog_published => if (host.app) |app| app.catalog_published else false,
        else => null,
    };
}

fn openSettings(host: *Host, page: ?p.SettingsPage) !void {
    if (host.bar.settings_app != null) {
        try @import("native_settings.zig").requestExternal(host, page, settingsOpen(host));
        host.bar.dismiss();
    } else {
        const target = page orelse if (host.bar.settings.open) return else p.SettingsPage.general;
        if (std.meta.stringToEnum(@import("taskbar/native_settings.zig").Page, @tagName(target)) == null) return error.Unsupported;
        host.bar.openSettings(target);
    }
}

pub fn action(context: *anyopaque, caller: Caller, request: p.Action) !?void {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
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
                    if (@import("native_ipc.zig").settingsWindow(scene)) |surface| c.window_close(surface);
                },
            }
        },
        .launch_app => |args| {
            if (args.uris.len != 0) return error.Unsupported;
            if (!app.catalog_published) return error.Unavailable;
            const entry = for (app.catalog) |item| {
                if (std.mem.eql(u8, item.id, args.desktop_id)) break item;
            } else return error.UnknownDesktopId;
            const token = app.beginLaunch();
            app.worker.launchCatalog(&entry, args.uris, token) catch {
                app.endLaunch();
                return error.Unavailable;
            };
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
