//! Shared Settings/IPC setters. Save before applying, so a failed write leaves
//! the live configuration unchanged.
const std = @import("std");
const Server = @import("../Server.zig");
const config = @import("config");
const gpa = @import("../main.zig").gpa;
pub fn mode(server: *Server, value: config.loader.DesktopMode, persist: bool) !void {
    if (persist) {
        try config.setting_save.saveCompositor(gpa, server.io, server.config.path, "desktop_mode", value);
        server.persisted_desktop_mode = value;
    }
    server.config.compositor.desktop_mode = value;
    server.world.workspaces.setMode(server, value);
}
/// Taskbar and shortcut choices take effect even with a read-only config.
pub fn chooseMode(server: *Server, value: config.loader.DesktopMode) void {
    if (server.greeter_mode) return;
    mode(server, value, true) catch |err| {
        std.log.scoped(.config).warn("could not save desktop_mode: {}", .{err});
        mode(server, value, false) catch unreachable;
    };
}
/// Return to the last stacking or tiled mode.
pub fn toggleMode(server: *Server) void {
    const manager = &server.world.workspaces;
    chooseMode(server, if (manager.active) manager.last_stacking else manager.last_tiled);
}

pub fn chooseMonitorLayout(output: *@import("../Output.zig"), value: config.workspace_layout.Layout) void {
    const server = output.server;
    const manager = &server.world.workspaces;
    if (!manager.active) chooseMode(server, manager.last_tiled);
    layout(server, output.workspace_id, value);
}
pub fn gap(server: *Server, value: u32, persist: bool) !void {
    if (value > 512) return error.InvalidGap;
    if (persist) try config.setting_save.saveCompositor(gpa, server.io, server.config.path, "window_gap", value);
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

pub fn floatingApps(server: *Server, values: []const []const u8, persist: bool) !void {
    const a = server.config.arena.allocator();
    const owned = try a.alloc([]const u8, values.len);
    for (values, owned) |value, *dest| dest.* = try a.dupe(u8, value);
    if (persist) try config.setting_save.saveCompositor(gpa, server.io, server.config.path, "floating_apps", values);
    server.config.compositor.floating_apps = owned;
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| @import("../auto_tiling.zig").observe(top);
    server.world.workspaces.tiler.schedule(server);
    if (server.input.open_control_center) |cc| cc.refresh();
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
    if (slot.output) |output| if (output.isProxy()) {
        if (output.taskbar) |bar| bar.applyDesktopMode();
        server.input.window_menu.desktopModeChanged();
    };
    if (server.input.open_control_center) |cc| cc.refresh();
}
