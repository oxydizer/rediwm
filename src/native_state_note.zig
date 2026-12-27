//! Tells the desktop host that something Settings shows has changed. Only a
//! note: the host reads the state once, after the current dispatch.
const c = @import("native_scene");

/// A key, button or contact was released: a setting may have waited for it. It
/// is applied after this dispatch, when grabs have ended too.
pub fn settled(server: *c.struct_server) void {
    if (!server.settings_waiting) return;
    server.settings_waiting = false;
    changed(server);
}

pub fn changed(server: *c.struct_server) void {
    const host = server.desktop_input;
    if (host == null) return;
    if (host.*.state_changed) |tell| tell(host.*.context);
}

pub fn windows(server: *c.struct_server) void {
    const host = server.desktop_input;
    if (host == null) return;
    if (host.*.window_wait_changed) |tell| tell(host.*.context);
}
