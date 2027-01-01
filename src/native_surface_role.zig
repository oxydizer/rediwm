const c = @import("native_scene");
const sound = @import("audio/window_sound.zig");

pub fn windowSound(s: *c.struct_surface, action: sound.Action) void {
    if (s.top == null or s.map_id == 0 or (action != .map and s.window_sound == 0)) return;
    const server: *c.struct_server = s.server;
    if (server.desktop_input == null or server.retiring_clients) return;
    const host = server.desktop_input;
    const notify = host.*.window_sound orelse return;
    if (action == .commit and (s.fullscreen or s.window.ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN or
        (s.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED) != s.maximized or
        sound.current(s.window_sound, s.maximized))) return;
    const visible = server.locker == null and server.head_count != 0 and server.desktop_gone == 0 and
        s.owner == null and !s.modal and s.tab_group == null and !s.minimized and !s.desktop_hidden and
        presentAny(s) and @import("native_workspace.zig").visible(s);
    const cue = sound.observe(&s.window_sound, action, s.maximized, visible) orelse return;
    notify(host.*.context, @backingInt(cue));
}

/// Whether the surface is a toplevel window. X11 menus and other
/// override-redirect windows are not.
pub fn isWindow(surface: *const c.struct_surface) bool {
    return surface.top != null or (surface.xwindow != null and !surface.x_unmanaged);
}

/// A mapped window may be minimized, covered or on another workspace.
pub fn presentAny(surface: *const c.struct_surface) bool {
    return surface.map_id != 0 and isWindow(surface) and surface.base != null and surface.visual.buffer != null and surface.visual.buffer.*.image != null;
}
