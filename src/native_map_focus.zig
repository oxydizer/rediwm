//! Which new window takes the keyboard, by Classic's rule in
//! `window_map_focus.zig`. X11 windows count like any other. Explicit grants
//! (activation tokens, launches from the shell) come on top of this.
const c = @import("native_scene");
const pending = @import("native_pending_focus.zig");
const policy = @import("window_map_focus.zig");
const wl = @import("native_resource.zig");
const workspace = @import("native_workspace.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Server = c.struct_server;
const Surface = c.struct_surface;

const Window = struct {
    pub fn pid(surface: *Surface) ?i32 {
        // Every X11 window belongs to Xwayland as far as Wayland knows.
        if (surface.xwindow != null) return if (surface.x_pid > 0) surface.x_pid else null;
        if (surface.base == null) return null;
        const client = c.wl_resource_get_client(surface.base) orelse return null;
        var process: c.pid_t = 0;
        c.wl_client_get_credentials(client, &process, null, null);
        return process;
    }
    pub fn owner(surface: *Surface) ?*Surface {
        return surface.owner;
    }
};

fn find(server: *Server, id: u64) ?*Surface {
    if (id == 0) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (surface.map_id == id) return surface;
    return null;
}

/// The window the user works in, or is about to: the seat may not have taken
/// up the last one yet. Also while a menu or the lock screen has the keyboard
/// for now.
fn current(server: *Server, new: *const Surface) ?*Surface {
    var found: ?*Surface = null;
    if (server.locker != null) {
        found = find(server, server.locker.*.restore_id);
    } else {
        if (server.pending_focus != new.map_id) found = find(server, server.pending_focus);
        if (found == null and server.seat != null) found = server.seat.*.selected;
    }
    const window = c.window_owner(found orelse return null);
    return if (window.*.map_id != 0 and isWindow(window) and !window.*.minimized and workspace.visible(window)) window else null;
}

/// Second in the order of last use, as in Classic's list: after the window
/// used last, or about to be, on whatever workspace that is.
fn behindLast(server: *Server, new: *Surface) void {
    var last = find(server, server.pending_focus);
    if (last == null) {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |s| {
            if (s == new or s.map_id == 0 or !isWindow(s) or s.minimized) continue;
            if (s.focus_order > if (last) |found| found.focus_order else 0) last = s;
        }
    }
    server.focus_sequence +|= 1;
    new.focus_order = server.focus_sequence;
    if (last) |window| {
        server.focus_sequence +|= 1;
        window.focus_order = server.focus_sequence;
    }
}

/// A window has just mapped. False without a desktop, where nothing here
/// applies. `pending_focus` counts at the seat's next look at the scene, and
/// after a move, resize or drag, a menu or the lock screen.
pub fn apply(surface: *Surface) bool {
    // The headless scene has no seat.
    if (!@hasDecl(c, "seat_init")) return false;
    const server = surface.server;
    if (server.*.desktop_input == null) return false;
    const front = current(server, surface);
    const wanted = policy.Map{
        .visible = workspace.visible(surface),
        .rule_focus = @import("native_window_rules.zig").mapFocus(surface),
        .behind_game = if (front) |window| @import("native_game.zig").isGame(window) and policy.behindGame(*Surface, window, surface, Window) else false,
    };
    if (wanted.takesFocus()) {
        pending.opened(server, surface.map_id);
        server.*.desktop_selected = false;
        c.window_raise(surface);
        return true;
    }
    // A dialog may have been promised the focus of its owner.
    if (server.*.pending_focus == surface.map_id) pending.clear(server);
    behindLast(server, surface);
    // It is there, and nobody has seen it: unless it is always on top, in view.
    if (!(wanted.visible and c.window_always_on_top(surface))) c.window_set_attention(surface, true);
    if (front) |window| {
        // Behind it, out of sight too; a pinned window comes back up by its
        // own rule, and a dialog stays with its owner.
        if (surface.owner == null and window != surface) c.rediwm_node_place_below(&surface.tree.*.node, &window.tree.*.node);
    } else if (server.*.locker == null and server.*.pending_focus == 0 and wanted.visible) {
        // Else the seat would pick it as the only window there is.
        server.*.desktop_selected = true;
    }
    return true;
}
