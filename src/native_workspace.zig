//! Shared native scene/seat workspace membership. Numbered workspaces are
//! fixed stacking views in this increment, synchronized across outputs.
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
    return @as(u32, 1) << @intCast(normalize(id) - 1);
}

pub fn owner(surface: *const Surface) *const Surface {
    var root = surface;
    while (root.owner != null) root = root.owner;
    return root;
}

pub fn slot(surface: *const Surface) u32 {
    const window = owner(surface);
    // A hidden tab group member is wherever its group has gone.
    return normalize(if (window.tab_hidden) window.server.*.tab_host.*.front.?(window).*.workspace_id else window.workspace_id);
}

/// Layer, lock, desktop and IME surfaces are not workspace members. An
/// unmanaged X11 menu follows its managed owner (or its initial workspace).
pub fn visible(surface: *const Surface) bool {
    if (!isWindow(surface) and !surface.x_unmanaged) return true;
    if (owner(surface).tab_hidden) return false;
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
