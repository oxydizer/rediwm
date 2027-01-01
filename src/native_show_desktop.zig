//! Show Desktop in Clint, by the rules of `desktop_model/show_desktop.zig`:
//! the toggle for the taskbar, the key and IPC, and what the seat tells the
//! taskbar's peek. The peek itself is the taskbar's (`taskbar/native.zig`).
const c = @import("native_scene");
const model = @import("desktop_model").show_desktop;
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const workspace = @import("native_workspace.zig");
const windows = @import("native_seat_windows.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
/// Only the whole desktop has a layout; the seat alone is tested without one.
const installed = @hasDecl(@import("root"), "Host");

/// A window of its own on the workspace in view. Dialogs go with their owner,
/// and a tab behind its group's front is not in view.
fn candidate(surface: *Surface) bool {
    return isWindow(surface) and surface.map_id != 0 and surface.owner == null and !surface.minimized and workspace.visible(surface);
}

export fn desktop_showing_desktop(server: *Server) bool {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (surface.desktop_hidden and candidate(surface)) return true;
    return false;
}

/// False while something holds the input or the screen.
export fn desktop_show_desktop(server: *Server) bool {
    const seat = windows.freeSeat(server) catch return false;
    var shown = false;
    var hidden = false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (candidate(surface)) if (surface.desktop_hidden) {
        hidden = true;
    } else {
        shown = true;
    };
    switch (model.toggle(shown, hidden)) {
        .nothing => return true,
        .hide => hide(server, seat),
        .show => show(server, seat),
    }
    c.window_refresh(server);
    @import("native_seat_focus.zig").sync(seat);
    server.full_repaint = true;
    c.desktop_changed(server);
    @import("native_state_note.zig").changed(server);
    return true;
}

fn hide(server: *Server, seat: *c.struct_seat) void {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!isWindow(surface) or !workspace.visible(surface)) continue;
        surface.desktop_focus = seat.selected == @as([*c]Surface, surface);
        if (!candidate(surface)) continue;
        surface.desktop_hidden = true;
        if (comptime installed) @import("native_auto_layout.zig").cancelWindowSlide(surface);
    }
    // The desktop has the keyboard, not whichever window comes next.
    seat.selected = null;
    server.desktop_selected = true;
}

/// Everything back in its place, and the keyboard with the window that had it.
fn show(server: *Server, seat: *c.struct_seat) void {
    var focus: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!isWindow(surface) or !workspace.visible(surface)) continue;
        if (candidate(surface)) surface.desktop_hidden = false;
        if (surface.desktop_focus) focus = surface;
        surface.desktop_focus = false;
    }
    if (focus) |surface| if (c.window_visible(surface)) c.seat_activate_window(seat, surface);
}

export fn desktop_peek_allowed(server: *Server) bool {
    _ = windows.freeSeat(server) catch return false;
    return true;
}

/// A key or a touch: the windows are back in the next picture.
export fn desktop_peek_end(server: *Server) void {
    server.desktop_peek_ended = true;
    if (server.desktop_gone == 0) return;
    server.desktop_gone = 0;
    c.desktop_changed(server);
}

export fn desktop_peek_interrupted(server: *Server) bool {
    defer server.desktop_peek_ended = false;
    return server.desktop_peek_ended;
}
