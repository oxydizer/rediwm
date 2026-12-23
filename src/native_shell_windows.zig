// What the desktop App learns about client windows.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;

export fn desktop_newest_window(server: *const Server) u64 {
    return server.newest_window;
}

export fn desktop_windows_changed(server: *Server) void {
    if (server.desktop_input == null or server.publish == null) return;
    server.windows_revision += 1;
    c.desktop_changed(server);
}

// Whether a launch has produced a window mapped after `after`.
export fn desktop_window_appeared(server: *Server, pid: i32, app_id: [*c]const u8, length: usize, after: u64) bool {
    var app_match = false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.base == null or !isWindow(surface) or surface.map_id <= after) continue;
        // An invisible workspace still owns a real mapped image. A window
        // hidden by any other reason keeps the previous completion policy.
        if (surface.root == null and (workspace.visible(surface) or surface.visual.buffer.*.image == null)) continue;
        var owner: c.pid_t = undefined;
        c.wl_client_get_credentials(c.wl_resource_get_client(surface.base), &owner, null, null);
        // Only a direct child can take focus from a running client. App IDs
        // are self-reported and only complete launch feedback.
        if (pid > 0 and owner == pid) {
            if (workspace.visible(surface)) server.pending_focus = surface.map_id;
            return true;
        }
        if (length != 0 and surface.app_id != null and std.mem.eql(u8, std.mem.span(surface.app_id), app_id[0..length])) app_match = true;
    }
    return app_match;
}

// Dialogs count as their owner, which is what the taskbar shows.
fn activeWindow(server: *Server) u64 {
    const focused = server.focused_window;
    if (focused == 0) return 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == focused) return c.window_owner(surface).*.map_id;
    }
    return focused;
}

fn listed(surface: *const Surface) bool {
    return surface.base != null and isWindow(surface) and workspace.visible(surface) and surface.owner == null and
        surface.map_id != 0 and surface.visual.buffer.*.image != null;
}

// Returns the full count, also when it exceeds the capacity.
export fn desktop_windows(server: *Server, out: [*c]c.struct_desktop_window, capacity: usize) usize {
    const active = activeWindow(server);
    var count: usize = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!listed(surface)) continue;
        if (count < capacity) out[count] = .{
            .id = surface.map_id,
            .active = surface.map_id == active,
            .minimized = surface.minimized,
            .title = if (surface.title != null) surface.title else "",
            .app_id = if (surface.app_id != null) surface.app_id else "",
        };
        count += 1;
    }
    return count;
}
