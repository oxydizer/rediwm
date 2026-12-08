//! Whether a window is shown: neither it nor an owner is minimized or on a
//! workspace that is out of view. A dialog is not minimized with its owner,
//! only hidden with it, so anything picking a window to focus checks
//! `visible`: focusing a hidden modal dialog restores its owner.
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");

pub fn visible(top: *Top) bool {
    var next: ?*Top = top;
    var depth: usize = 0;
    while (next) |ancestor| : (depth += 1) {
        if (depth == 32 or ancestor.minimized or !@import("workspaces.zig").visible(ancestor)) return false;
        next = ancestor.parentWindow();
    }
    return true;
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

/// Restores `top` and any owner of it that is minimized, so the window about
/// to take focus is shown.
pub fn restoreOwners(top: *Top) void {
    var next: ?*Top = top;
    var depth: usize = 0;
    while (next) |ancestor| : (depth += 1) {
        if (depth == 32) break;
        if (ancestor.minimized) ancestor.restore();
        next = ancestor.parentWindow();
    }
}
