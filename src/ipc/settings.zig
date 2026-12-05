//! Settings operations shared by IPC; independent of an open Settings window.
const std = @import("std");
const Server = @import("../Server.zig");
const protocol = @import("protocol.zig");
const theme = @import("ui").theme;
const save = @import("config").setting_save;
const wallpapers = @import("../wallpapers.zig");
const gpa = @import("../main.zig").gpa;

pub fn services(server: *Server, a: std.mem.Allocator) !protocol.Response {
    const client = server.getSystemd() catch return .{ .err = "ServicesUnavailable" };
    client.lease();
    if (!client.busy() and !client.awaitingList() and !client.analyzed) client.analyze();
    const units = client.snapshot.units.items;
    const result = try a.alloc(protocol.ServiceData, units.len);
    for (units, result) |unit, *row| row.* = .{
        .name = unit.name,
        .description = unit.description,
        .active = unit.active,
        .sub = unit.sub,
        .startup = unit.startup,
        .trigger = unit.trigger,
        .activation_us = unit.time_us,
        .editable = unit.editable(),
    };
    return .{ .ok = .{ .services = .{
        .available = client.available(),
        .loading = client.awaitingList() or client.loading,
        .analyzing = client.analyzing,
        .timing_available = client.analyzed,
        .action_pending = client.action_pending,
        .boot_us = client.boot_us,
        .status = client.status(),
        .services = result,
    } } };
}

pub fn wallpaper(server: *Server, a: std.mem.Allocator) !protocol.Response {
    return .{ .ok = .{ .wallpaper = .{
        .configured = server.config.compositor.wallpaper,
        .resolved_path = @import("../config_runtime/theme_pack.zig").wallpaperPath(server, a) catch null,
        .displayed_path = server.wallpaper_displayed_path,
        .loading = server.wallpaper_loader != null,
        .failed = server.wallpaper_failed,
        .width = if (server.wallpaper) |w| @intCast(w.width()) else null,
        .height = if (server.wallpaper) |w| @intCast(w.height()) else null,
    } } };
}

pub fn setWallpaper(server: *Server, path: []const u8, persist: bool) !void {
    // Validate existence before saving; decode remains on the wallpaper worker.
    const resolved = try wallpapers.resolve(gpa, server.io, path);
    defer gpa.free(resolved);
    const stat = try std.Io.Dir.cwd().statFile(server.io, resolved, .{});
    if (stat.kind != .file) return error.InvalidWallpaper;
    const owned = try server.config.arena.allocator().dupe(u8, path);
    if (persist) try save.saveCompositor(gpa, server.io, server.config.path, "wallpaper", path);
    server.config.compositor.wallpaper = owned;
    server.reloadWallpaper();
    if (server.input.open_control_center) |cc| cc.refresh();
}

pub fn setAccent(server: *Server, color: [4]f32, persist: bool) !void {
    if (persist) try save.saveAccent(gpa, server.io, server.theme_path orelse server.config.path, color);
    theme.global.accent = color;
    @import("../control_center/sections/appearance.zig").refreshTheme(server, false);
    if (server.input.open_control_center) |cc| cc.refresh();
}

pub fn setNightLight(server: *Server, enabled: ?bool, temperature: ?u16, persist: bool) !void {
    var cfg = server.config.night_light;
    if (enabled) |value| cfg.enabled = value;
    if (temperature) |value| cfg.temperature = value;
    if (persist) try save.saveNightLightConfig(gpa, server.io, server.config.path, cfg);
    server.config.night_light = cfg;
    server.night_light.reconfigure(cfg);
    if (server.input.open_control_center) |cc| cc.refresh();
}

pub fn getTheme(server: *Server, a: std.mem.Allocator) !protocol.Response {
    const names = @typeInfo(theme.Theme).@"struct".field_names;
    const entries = try a.alloc(protocol.ThemeToken, names.len);
    inline for (names, 0..) |name, i| {
        entries[i] = .{ .name = name };
        const value = @field(theme.global, name);
        const T = @FieldType(theme.Theme, name);
        if (T == [4]f32 or T == ?[4]f32) entries[i].color = value else if (T == []const u8) entries[i].text = value else if (T == bool) entries[i].boolean = value else if (@typeInfo(T) == .float) entries[i].number = value else if (@typeInfo(T) == .@"enum") entries[i].text = @tagName(value) else @compileError("unhandled theme token " ++ name);
    }
    return .{ .ok = .{ .theme = .{ .tokens = .{ .entries = entries }, .path = server.theme_path, .dark_mode = server.config.compositor.dark_mode } } };
}
