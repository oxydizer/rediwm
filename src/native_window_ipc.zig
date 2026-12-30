//! Window and workspace commands over IPC, with Classic's meaning. They use
//! the seat's ordinary activation and window policy, never synthetic input.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const workspace = @import("native_workspace.zig");
const windows = @import("native_seat_windows.zig");
const Change = @import("native_layout_undo.zig").Transaction;
const groups = @import("native_tab_group.zig");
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
    run(scene, action) catch |err| switch (err) {
        // Classic names the window for these and not for the others.
        error.UnknownWindow => {
            const id = switch (action) {
                .close_window => |args| args.id orelse return err,
                inline .focus_window, .move_window_to => |args| args.id,
                else => return err,
            };
            return .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id}) };
        },
        error.UnknownOutput => return .{ .err = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{action.move_window_to.output.?}) },
        else => return err,
    };
    return .{ .ok = .handled };
}

/// A tab behind the front of its group has no place, size or state of its own,
/// so a command for one would act on nothing or pull it out of step.
fn shown(scene: *Server, id: u64) !void {
    const owner = workspace.owner(try windows.ipcWindow(scene, id));
    if (owner.tab_hidden) return error.WindowNotVisible;
}

/// Null follows the desktop mode.
pub fn layoutCode(layout: ?@import("config").workspace_layout.Layout) c.enum_desktop_workspace_layout {
    return switch (layout orelse return c.WORKSPACE_LAYOUT_MODE) {
        .floating => c.WORKSPACE_LAYOUT_FLOATING,
        .split => c.WORKSPACE_LAYOUT_SPLIT,
        .scrolling => c.WORKSPACE_LAYOUT_SCROLLING,
    };
}

fn run(scene: *Server, action: p.Action) !void {
    switch (action) {
        inline .minimize_window, .maximize_window, .fullscreen_window, .move_to_workspace, .move_window_to, .set_window_size => |args| try shown(scene, args.id),
        else => {},
    }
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
        .move_window_to => |args| {
            try windows.ipcMutationAllowed(scene);
            var change = Change.start(scene, &.{workspace.slot(try windows.ipcWindow(scene, args.id))});
            defer change.end();
            try @import("native_window.zig").ipcMove(scene, args.id, args.x, args.y, args.output);
        },
        .set_window_size => |args| {
            try windows.ipcMutationAllowed(scene);
            var change = Change.start(scene, &.{workspace.slot(try windows.ipcWindow(scene, args.id))});
            defer change.end();
            change.resized = .{ .id = args.id, .width = args.width, .height = args.height };
            try @import("native_window.zig").ipcResize(scene, args.id, args.width, args.height);
        },
        .set_workspace_layout => |args| try windows.ipcSetWorkspaceLayout(scene, args.workspace, layoutCode(args.layout)),
        .tiling_action => |args| try windows.ipcTiling(scene, args.id, switch (args.action) {
            .toggle_floating => c.SHORTCUT_LAYOUT_FLOAT,
            .toggle_workspace_tiling => c.SHORTCUT_LAYOUT_WORKSPACE,
            .toggle_split => c.SHORTCUT_LAYOUT_ROTATE,
            .swap_left => c.SHORTCUT_LAYOUT_SWAP_LEFT,
            .swap_right => c.SHORTCUT_LAYOUT_SWAP_RIGHT,
            .swap_up => c.SHORTCUT_LAYOUT_SWAP_UP,
            .swap_down => c.SHORTCUT_LAYOUT_SWAP_DOWN,
            .resize_split_left => c.SHORTCUT_LAYOUT_RESIZE_LEFT,
            .resize_split_right => c.SHORTCUT_LAYOUT_RESIZE_RIGHT,
            .resize_split_up => c.SHORTCUT_LAYOUT_RESIZE_UP,
            .resize_split_down => c.SHORTCUT_LAYOUT_RESIZE_DOWN,
            .always_float_app => c.SHORTCUT_ALWAYS_FLOAT_APP,
            .always_tile_app => c.SHORTCUT_ALWAYS_TILE_APP,
            .forget_app_floating => c.SHORTCUT_FORGET_APP,
            .consume_left => c.SHORTCUT_LAYOUT_CONSUME_LEFT,
            .consume_right => c.SHORTCUT_LAYOUT_CONSUME_RIGHT,
            .cycle_column_width => c.SHORTCUT_LAYOUT_CYCLE_WIDTH,
        }),
        .tab_group_join => |args| {
            const member = try windows.ipcWindow(scene, args.id);
            const target = try windows.ipcWindow(scene, args.into);
            const index: ?usize = if (args.index) |at| @intCast(@min(at, std.math.maxInt(u32))) else null;
            groups.join(target, member, index) catch |err| return switch (err) {
                error.GroupFull => error.TabGroupFull,
                else => err,
            };
        },
        .tab_group_leave => |args| {
            const member = try windows.ipcWindow(scene, args.id);
            if (member.tab_group == null) return error.NotInTabGroup;
            groups.detach(member);
        },
        .show_desktop => {
            try windows.ipcMutationAllowed(scene);
            if (!c.desktop_show_desktop(scene)) return error.Busy;
        },
        .undo => {
            const host = scene.desktop_input orelse return error.Unavailable;
            try @import("native_desktop_services.zig").undoLast(Host.from(host.*.context));
        },
        else => return error.Unsupported,
    }
}
