//! Whether a window is shown: neither it nor an owner is minimized, hidden by
//! Show Desktop or on a workspace that is out of view. A dialog is not minimized with its owner,
//! only hidden with it, so anything picking a window to focus checks
//! `visible`: focusing a hidden modal dialog restores its owner.
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");

pub fn visible(top: *Top) bool {
    return @import("desktop_model").workspace_visibility.withOwners(top, inView);
}

fn inView(top: *Top) bool {
    return !top.desktop_hidden and @import("workspaces.zig").visible(top);
}

/// Reapplies every window's visibility after an owner was minimized, restored
/// or reparented, so its dialogs follow it.
pub fn refresh(server: *Server) void {
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (top.in_world and !top.closing) top.applyVisualTransform(Top.nowMs());
    }
    server.refreshTaskbars();
    server.scheduleFrames();
}

/// Restores `top` and any owner of it that is minimized or that Show Desktop
/// has hidden, so the window about to take focus is shown.
pub fn restoreOwners(top: *Top) void {
    var next: ?*Top = top;
    var depth: usize = 0;
    var came_back = false;
    defer if (came_back) refresh(top.server);
    while (next) |ancestor| : (depth += 1) {
        if (depth == 32) break;
        if (ancestor.desktop_hidden) {
            ancestor.desktop_hidden = false;
            came_back = true;
        }
        if (ancestor.minimized) ancestor.restore();
        next = ancestor.parentWindow();
    }
}
