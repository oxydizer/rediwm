//! Tells the desktop host that something Settings shows has changed. Only a
//! note: the host reads the state once, after the current dispatch.
const c = @import("native_scene");

pub fn changed(server: *c.struct_server) void {
    const host = server.desktop_input;
    if (host == null) return;
    if (host.*.state_changed) |tell| tell(host.*.context);
}
