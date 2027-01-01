//! One shortcut to launch an application, raise it, or return to the last app.
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const apps = @import("../start_menu/applications.zig");
const windows = @import("../start_menu/menu_windows.zig");
const workspaces = @import("../workspaces.zig");
const visible = @import("../window_visibility.zig").visible;
const log = @import("std").log.scoped(.config);

fn matches(top: *Toplevel, entry: *const apps.AppEntry) bool {
    return windows.belongs(workspaces.root(top), entry.id, entry.startup_wm_class);
}

fn activate(server: *Server, top: *Toplevel) void {
    if (top.minimized) top.restore() else server.world.focus(top);
    if (server.getDefaultOutput()) |output| server.world.navigateTo(top, output);
}

pub fn run(server: *Server, id: []const u8) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    const snapshot = server.start_menu_catalog.retainSnapshot();
    defer snapshot.release();
    const entry = apps.entryForAppId(snapshot.entries, id) orelse {
        log.warn("toggle_app: unknown application '{s}'", .{id});
        return;
    };
    const focused = @import("../ipc/handlers.zig").findFocusedToplevel(server);
    const world = &server.world;
    var stack = world.toplevels.iterator(.forward);
    const returning = if (focused) |top| matches(top, entry) else false;
    if (returning) {
        // Revealing another workspace may have focused an intermediate window.
        if (world.app_return_id) |previous| {
            if (server.findToplevelById(previous)) |top| {
                if (windows.listed(top) and top.isMapped() and !top.minimized and !top.rail.parked and
                    (visible(top) or top.parentWindow() == null) and !matches(top, entry))
                    return activate(server, top);
            }
        }
        // Also works after a cold launch or ordinary mouse activation.
        while (stack.next()) |top| {
            if (top.isMapped() and visible(top) and !top.rail.parked and !matches(top, entry))
                return activate(server, top);
        }
        return;
    }

    // Prefer a visible window. Only explicitly restore or reveal an owner,
    // never a dialog hidden by its minimized parent.
    var target: ?*Toplevel = null;
    while (stack.next()) |top| {
        if (!windows.listed(top) or !top.isMapped() or !matches(top, entry)) continue;
        if (visible(top)) {
            target = top;
            break;
        }
        if (target == null and top.parentWindow() == null) target = top;
    }
    if (target) |top| {
        const previous = if (focused) |current| current.id else null;
        activate(server, top);
        world.app_return_id = previous;
        return;
    }
    if (server.launch_feedback.pendingDesktop(entry.id)) return;
    @import("../start_menu/launch.zig").launch(@import("../main.zig").gpa, server, entry) catch |err| {
        log.warn("could not launch '{s}': {}", .{ entry.id, err });
    };
}
