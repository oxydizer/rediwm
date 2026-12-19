//! Shared Settings/IPC setters. Save before applying, so a failed write leaves
//! the live configuration unchanged.
const std = @import("std");
const Server = @import("../Server.zig");
const config = @import("config");
const order = @import("setting_order.zig");
const jobs = @import("save_jobs.zig");

const ModeChange = struct { value: config.loader.DesktopMode, choice: u64 };

pub fn mode(server: *Server, value: config.loader.DesktopMode, persist: bool) !void {
    _ = try requestMode(server, value, persist, null);
}

pub fn requestMode(server: *Server, value: config.loader.DesktopMode, persist: bool, reply: ?jobs.Reply) !bool {
    const change: ModeChange = .{ .value = value, .choice = server.setting_order.mode_choice };
    if (persist) {
        try order.save(server, .desktop_mode, saveMode, .{value}, .{ .reply = reply }, change, modeSaved);
        return true;
    }
    if (try order.deferIfPending(server, .desktop_mode, change, applyTemporaryMode, reply)) return true;
    try applyTemporaryMode(server, change);
    return false;
}

fn saveMode(a: std.mem.Allocator, io: std.Io, path: []const u8, value: config.loader.DesktopMode) !void {
    try config.setting_save.saveCompositor(a, io, path, "desktop_mode", value);
}

fn modeSaved(server: *Server, change: ModeChange, result: anyerror!void) void {
    result catch return;
    server.persisted_desktop_mode = change.value;
    applyTemporaryMode(server, change) catch unreachable;
    if (server.input.open_control_center) |cc| cc.refresh();
}

fn applyTemporaryMode(server: *Server, change: ModeChange) anyerror!void {
    if (change.choice == server.setting_order.mode_choice) applyMode(server, change.value);
}

fn applyMode(server: *Server, value: config.loader.DesktopMode) void {
    server.config.compositor.desktop_mode = value;
    server.world.workspaces.setMode(server, value);
}

/// Taskbar and shortcut choices take effect immediately, even with a
/// read-only config. A completion updates the saved mode, not the live one:
/// rapid toggles may already have selected a newer mode.
pub fn chooseMode(server: *Server, value: config.loader.DesktopMode) void {
    if (server.greeter_mode) return;
    server.setting_order.mode_choice +%= 1;
    applyMode(server, value);
    order.save(server, .desktop_mode, saveMode, .{value}, .{}, value, modeChoiceSaved) catch |err|
        std.log.scoped(.config).warn("could not queue desktop_mode: {}", .{err});
}

fn modeChoiceSaved(server: *Server, value: config.loader.DesktopMode, result: anyerror!void) void {
    result catch |err| {
        std.log.scoped(.config).warn("could not save desktop_mode: {}", .{err});
        return;
    };
    server.persisted_desktop_mode = value;
}

/// Return to the last stacking or tiled mode.
pub fn toggleTarget(server: *Server) config.loader.DesktopMode {
    const manager = &server.world.workspaces;
    return if (manager.active) manager.last_stacking else manager.last_tiled;
}

pub fn toggleMode(server: *Server) void {
    chooseMode(server, toggleTarget(server));
}
pub fn gap(server: *Server, value: u32, persist: bool) !void {
    _ = try requestGap(server, value, persist, null);
}

pub fn requestGap(server: *Server, value: u32, persist: bool, reply: ?jobs.Reply) !bool {
    if (value > 512) return error.InvalidGap;
    if (persist) {
        try order.save(server, .gap, saveGap, .{value}, .{ .reply = reply }, value, gapSaved);
        return true;
    }
    if (try order.deferIfPending(server, .gap, value, applyGap, reply)) return true;
    try applyGap(server, value);
    return false;
}

fn saveGap(a: std.mem.Allocator, io: std.Io, path: []const u8, value: u32) !void {
    try config.setting_save.saveCompositor(a, io, path, "window_gap", value);
}

fn gapSaved(server: *Server, value: u32, result: anyerror!void) void {
    result catch return;
    applyGap(server, value) catch unreachable;
}

fn applyGap(server: *Server, value: u32) anyerror!void {
    server.config.compositor.window_gap = value;
    server.world.workspaces.tiler.schedule(server);
    if (server.input.open_control_center) |cc| cc.refresh();
}

/// Apply a change to the decoration extents of live workspace windows.
pub fn refreshWindowChrome(server: *Server) void {
    const manager = &server.world.workspaces;
    if (!manager.active) return;
    const applying = server.undo.applying;
    server.undo.applying = true;
    defer server.undo.applying = applying;
    server.input.clearGrab();

    const now = @import("../Toplevel.zig").nowMs();
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (!top.in_world or top.fullscreen) continue;
        top.finishSizeAnimation();
        top.syncChrome(true, now) catch |err| std.log.scoped(.config).warn("workspace window chrome: {}", .{err});
        if (top.maximized or top.tile != null) {
            const output = top.currentOutput() orelse continue;
            if (top.maximized) top.setMaximizedOn(output) else top.setTiledOn(output, top.tile.?);
        } else if (top.auto_target == null and top.backend == .xwayland and top.backend.xwayland.serverDecorations()) {
            // X11 positions refer to the client origin, including the frame offset.
            const size = top.clientGeometry();
            if (size.width > 0 and size.height > 0) _ = top.requestSize(size.width, size.height);
        }
    }
    manager.tiler.quiet = true;
    manager.tiler.schedule(server);
    server.scheduleFrames();
}

pub fn floatingApps(server: *Server, values: []const []const u8, persist: bool, reply: ?jobs.Reply) !bool {
    if (persist) {
        try order.save(server, .floating_apps, saveFloatingApps, .{values}, .{ .reload = true, .reply = reply }, {}, order.ignore);
        return true;
    }
    if (try order.deferIfPending(server, .floating_apps, values, applyFloatingApps, reply)) return true;
    try applyFloatingApps(server, values);
    return false;
}

fn applyFloatingApps(server: *Server, values: []const []const u8) anyerror!void {
    const a = server.config.arena.allocator();
    const owned = try a.alloc([]const u8, values.len);
    for (values, owned) |value, *dest| dest.* = try a.dupe(u8, value);
    server.config.compositor.floating_apps = owned;
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| @import("../auto_tiling.zig").observe(top);
    server.world.workspaces.tiler.schedule(server);
    if (server.input.open_control_center) |cc| cc.refresh();
}
fn saveFloatingApps(a: std.mem.Allocator, io: std.Io, path: []const u8, values: []const []const u8) !void {
    try config.setting_save.saveCompositor(a, io, path, "floating_apps", values);
}

/// A workspace's own layout; null follows the desktop mode again.
pub fn layout(server: *Server, id: u8, value: ?config.workspace_layout.Layout) void {
    if (id > 0 and id <= @import("../workspaces.zig").slot_count) {
        if (@import("../hybrid_zones.zig").settings(&server.world.workspaces, id) != null) {
            const requested = value orelse server.world.workspaces.defaultLayout();
            return @import("../hybrid_zones.zig").changeMode(server, id, switch (requested) {
                .floating => .classic,
                .scrolling => .scrolling,
                .split => .tiling,
            });
        }
    }
    if (id == 0 or id > 32 or !server.world.workspaces.active) return;
    if (server.input.tiling_grab) |grab| if (grab.workspace == id) server.input.finishTilingGrab(false);
    var transaction = @import("../layout_undo.zig").Transaction.begin(server, &.{id});
    defer transaction.finish();
    const manager = &server.world.workspaces;
    const previous = manager.layoutOf(id);
    const slot = &manager.slots[id - 1];
    if (!slot.exists) {
        slot.exists = true;
        slot.output = server.getDefaultOutput();
        if (slot.output) |out| slot.box = out.usableBox();
    }
    slot.layout = value;
    if (previous != .scrolling and manager.layoutOf(id) == .scrolling)
        @import("../scroll_tiling.zig").arrangeSnapped(server, id);
    manager.tiler.schedule(server);
    if (server.input.open_control_center) |cc| cc.refresh();
}
