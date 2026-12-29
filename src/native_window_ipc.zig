//! Window and workspace commands over IPC, with Classic's meaning. They use
//! the seat's ordinary activation and window policy, never synthetic input.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const windows = @import("native_seat_windows.zig");
const Host = @import("native_desktop.zig").Host;
const Server = c.struct_server;

/// An ordinary session's caller. Busy while the user drags, has a menu open
/// or types a password; a private test session goes through its own gate.
pub fn dispatch(context: *anyopaque, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    const host = Host.from(context);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    // Asking an app to close changes nothing here.
    if (action != .close_window) try windows.ipcMutationAllowed(scene);
    return perform(scene, allocator, action);
}

pub fn perform(scene: *Server, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    run(scene, action) catch |err| {
        // Classic names the window for these two and not for the others.
        const id = switch (action) {
            .focus_window => |args| args.id,
            .close_window => |args| args.id orelse return err,
            else => return err,
        };
        if (err != error.UnknownWindow) return err;
        return .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id}) };
    };
    return .{ .ok = .handled };
}

fn run(scene: *Server, action: p.Action) !void {
    switch (action) {
        // A close request is not an unmap: the client may ask for
        // confirmation, ignore the request, or terminate later.
        .close_window => |args| c.window_send_close(try @import("native_window.zig").closeTarget(scene, args.id)),
        .focus_window => |args| switch (c.seat_focus_window_id(scene.seat orelse return error.Unavailable, args.id)) {
            1 => {},
            -1 => return error.UnknownWindow,
            else => return error.Busy,
        },
        .minimize_window => |args| try windows.ipcWindowAction(scene, args.id, .minimize),
        .restore_window => |args| try windows.ipcWindowAction(scene, args.id, .restore),
        .maximize_window => |args| try windows.ipcWindowAction(scene, args.id, .maximize),
        // Classic currently treats output as advisory and toggles the
        // target on its present output. Retain that command contract.
        .fullscreen_window => |args| try windows.ipcWindowAction(scene, args.id, .fullscreen),
        .switch_workspace => |args| try windows.ipcSwitchWorkspace(scene, args.workspace),
        .move_to_workspace => |args| try windows.ipcMoveWorkspace(scene, args.id, args.workspace),
        else => return error.Unsupported,
    }
}
