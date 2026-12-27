//! Shared native scene/seat workspace membership. Numbered workspaces are
//! fixed stacking views in this increment, synchronized across outputs.
const c = @import("native_scene");
const Surface = c.struct_surface;
const Server = c.struct_server;
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");

pub const count = c.NATIVE_WORKSPACE_COUNT;

pub fn normalize(id: u32) u32 {
    return if (id == 0 or id > count) 1 else id;
}

pub fn active(server: *const Server) u32 {
    return normalize(server.workspace_id);
}

pub fn bit(id: u32) u32 {
    return @as(u32, 1) << @intCast(normalize(id) - 1);
}

pub fn owner(surface: *const Surface) *const Surface {
    var root = surface;
    while (root.owner != null) root = root.owner;
    return root;
}

pub fn slot(surface: *const Surface) u32 {
    return normalize(owner(surface).workspace_id);
}

/// Layer, lock, desktop and IME surfaces are not workspace members. An
/// unmanaged X11 menu follows its managed owner (or its initial workspace).
pub fn visible(surface: *const Surface) bool {
    if (!isWindow(surface) and !surface.x_unmanaged) return true;
    if (surface.server == null or !surface.server.*.workspace_enabled) return true;
    return slot(surface) == active(surface.server);
}

pub fn nextExisting(server: *const Server, forward: bool) u32 {
    const from = active(server) - 1;
    const existing = server.workspace_existing | bit(active(server));
    for (1..count + 1) |step| {
        const offset: u32 = @intCast(step);
        const index = if (forward) (from + offset) % count else (from + count - offset) % count;
        if (existing & bit(index + 1) != 0) return index + 1;
    }
    return active(server);
}

/// Which workspaces there are, for the taskbar, Settings and outside bars.
pub fn state(server: *Server, result: *c.struct_desktop_workspace_state) void {
    const id = active(server);
    result.* = .{ .enabled = server.workspace_enabled, .split_mode = server.automatic_layout, .split_active = server.automatic_layout and server.automatic_suspended & bit(id) == 0, .current = id, .existing = server.workspace_existing | bit(id), .occupied = 0, .floating = server.automatic_suspended };
    var windows = wl.Surfaces.init(&server.surfaces);
    while (windows.next()) |surface| {
        if (surface.owner != null or surface.map_id == 0 or !isWindow(surface) or surface.base == null or surface.visual.buffer.*.image == null) continue;
        result.occupied |= bit(slot(surface));
    }
    result.existing |= result.occupied;
}
