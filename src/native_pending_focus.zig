//! The window that gets the keyboard at the seat's next look at the scene, and
//! why. Every change goes through here, so that the reason never outlives it.
const c = @import("native_scene");
const Server = c.struct_server;

/// Asked for: a token, a launch from the shell, a dialog of the focused
/// window, or the end of a lock.
pub fn grant(server: *Server, id: u64) void {
    server.pending_focus = id;
    server.map_focus = 0;
}

/// Only because it opened. A move, resize or drag goes first.
pub fn opened(server: *Server, id: u64) void {
    server.pending_focus = id;
    server.map_focus = id;
}

pub fn clear(server: *Server) void {
    grant(server, 0);
}

/// Whether it waits for the end of a move, resize or drag.
pub fn yields(server: *const Server) bool {
    return server.map_focus != 0;
}
