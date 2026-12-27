//! What programs like docks and bars from outside follow. The rest of Clint
//! calls these, once such a program has asked for windows or workspaces.
const c = @import("native_scene");
const windows = @import("native_foreign_manager.zig");
const workspaces = @import("native_workspace_manager.zig");
const Resource = @import("native_resource.zig").Resource;

pub const hooks: c.struct_dock_hooks = .{ .sync = sync, .output_bound = bound, .output_gone = gone };

/// Sends what differs, whenever the shell looks at the desktop. Nothing about
/// it leaves while the session is locked.
fn sync(raw: [*c]c.struct_server) callconv(.c) void {
    const server: *c.struct_server = raw;
    if (server.locker != null) return;
    windows.sync(server);
    workspaces.sync(server);
}

fn bound(head: [*c]c.struct_output_head, output: Resource) callconv(.c) void {
    windows.outputBound(head, output);
    workspaces.outputBound(head, output);
}

/// No longer counted in `heads`, where the next display may get its place.
fn gone(head: [*c]c.struct_output_head) callconv(.c) void {
    windows.outputGone(head);
    workspaces.outputGone(head);
}
