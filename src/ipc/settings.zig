//! Settings operations shared by IPC; independent of an open Settings window.
const std = @import("std");
const Server = @import("../Server.zig");
const protocol = @import("protocol.zig");
const theme = @import("ui").theme;
const save = @import("config").setting_save;
const wallpapers = @import("../wallpapers.zig");
const order = @import("../config_runtime/setting_order.zig");
const jobs = @import("../config_runtime/save_jobs.zig");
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

fn validateWallpaper(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const resolved = try wallpapers.resolve(a, io, path);
    defer a.free(resolved);
    const stat = try std.Io.Dir.cwd().statFile(io, resolved, .{});
    if (stat.kind != .file) return error.InvalidWallpaper;
}

fn saveWallpaper(a: std.mem.Allocator, io: std.Io, config_path: []const u8, path: []const u8) !void {
    try validateWallpaper(a, io, path);
    try save.saveCompositor(a, io, config_path, "wallpaper", path);
}

pub fn setWallpaper(server: *Server, path: []const u8, persist: bool, reply: ?jobs.Reply) !bool {
    if (persist) {
        try order.save(server, .wallpaper, saveWallpaper, .{path}, .{ .reload = true, .reply = reply }, {}, order.ignore);
        return true;
    }
    if (try order.deferIfPending(server, .wallpaper, path, applyWallpaper, reply)) return true;
    try applyWallpaper(server, path);
    return false;
}

fn applyWallpaper(server: *Server, path: []const u8) anyerror!void {
    try validateWallpaper(gpa, server.io, path);
    server.config.compositor.wallpaper = try server.config.arena.allocator().dupe(u8, path);
    server.reloadWallpaper();
    if (server.input.open_control_center) |cc| cc.refresh();
}

pub fn setAccent(server: *Server, color: [4]f32, persist: bool, reply: ?jobs.Reply) !bool {
    for (color) |component| if (!std.math.isFinite(component) or component < 0 or component > 1)
        return error.InvalidColor;
    if (persist) {
        try order.save(server, .accent, save.saveAccent, .{color}, .{ .path = server.theme_path, .reply = reply }, color, accentSaved);
        return true;
    }
    if (try order.deferIfPending(server, .accent, color, applyAccent, reply)) return true;
    try applyAccent(server, color);
    return false;
}

fn accentSaved(server: *Server, color: [4]f32, result: anyerror!void) void {
    result catch return;
    applyAccent(server, color) catch unreachable;
}

fn applyAccent(server: *Server, color: [4]f32) anyerror!void {
    theme.global.accent = color;
    @import("../control_center/sections/appearance.zig").refreshTheme(server, false);
    if (server.input.open_control_center) |cc| cc.refresh();
}

const NightLightPatch = struct { enabled: ?bool, temperature: ?u16 };

pub fn setNightLight(server: *Server, enabled: ?bool, temperature: ?u16, persist: bool, reply: ?jobs.Reply) !bool {
    const change: NightLightPatch = .{ .enabled = enabled, .temperature = temperature };
    if (persist) {
        try order.save(server, .night_light, save.saveNightLightPatch, .{ enabled, temperature }, .{ .reply = reply }, change, nightLightSaved);
        return true;
    }
    if (try order.deferIfPending(server, .night_light, change, applyNightLight, reply)) return true;
    try applyNightLight(server, change);
    return false;
}

fn nightLightSaved(server: *Server, change: NightLightPatch, result: anyerror!void) void {
    result catch return;
    applyNightLight(server, change) catch unreachable;
}

fn applyNightLight(server: *Server, change: NightLightPatch) anyerror!void {
    var cfg = server.config.night_light;
    if (change.enabled) |value| cfg.enabled = value;
    if (change.temperature) |value| cfg.temperature = value;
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
