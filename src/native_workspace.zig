//! Shared native scene/seat workspace membership. Numbered workspaces are
//! fixed stacking views in this increment, synchronized across outputs.
const ring = @import("workspace_cycle.zig");
const c = @import("native_scene");
const Surface = c.struct_surface;
const Server = c.struct_server;
const isWindow = @import("native_surface_role.zig").isWindow;

pub const count = c.NATIVE_WORKSPACE_COUNT;

pub fn normalize(id: u32) u32 {
    return if (id == 0 or id > count) 1 else id;
}

pub fn active(server: *const Server) u32 {
    return normalize(server.workspace_id);
}

pub fn bit(id: u32) u32 {
    return ring.bit(normalize(id));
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
    comptime @import("std").debug.assert(count == ring.count);
    const current = active(server);
    return ring.next(current, server.workspace_existing | bit(current), forward) orelse unreachable;
}
