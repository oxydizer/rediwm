//! Private test input, separate from production IPC. Only a dedicated build
//! launched on the existing simulated KMS seat fixture can accept the action.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const launch_policy = @import("session/launch_policy.zig");
const Server = c.struct_server;
const geometry = @import("ipc/motion_geometry.zig");
const Point = geometry.Point;

pub fn fixture(host: *Host) bool {
    return host.managed_seat and !host.verifiedLogin() and
        host.preferences != null and host.preferences.?.ipc.automation and
        launch_policy.simulatedKmsFixture(host.env);
}

fn absolute(server: *const Server, args: @FieldType(p.Action, "move_cursor")) !Point {
    if (server.head_count == 0) return error.NoOutput;
    const head = if (args.output) |name| blk: {
        for (server.heads[0..server.head_count]) |*candidate| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&candidate.mode.name, 0))) break :blk candidate;
        }
        return error.UnknownOutput;
    } else &server.heads[0];
    return geometry.absolute(head.box, args.x, args.y);
}

// Native's actual live layout setter and gap preference. There is no
// compositor-side ordered persistent config writer for these commands yet.
fn temporaryLayout(host: *Host, scene: *Server, action: p.Action) !void {
    switch (action) {
        .set_desktop_mode => |args| if (args.persist or args.mode == .canvas or args.mode == .scrolling) return error.Unsupported,
        .set_window_gap => |args| {
            if (args.persist) return error.Unsupported;
            if (args.gap > 512) return error.InvalidGap;
        },
        else => return error.Unsupported,
    }
    try @import("native_seat_windows.zig").ipcMutationAllowed(scene);
    const reload = &host.config_reload;
    // A saved read or Settings-owned preview must not be overwritten by
    // synthetic test state. No queued file write or persistence is implied.
    if (reload.inflight or reload.dirty or reload.owed or reload.preview.client != null or reload.preview.shown != null) return error.Busy;
    const prefs = if (host.preferences) |*value| value else return error.Unavailable;
    switch (action) {
        .set_desktop_mode => |args| {
            const enabled = switch (args.mode) {
                .classic => false,
                .tiling => true,
                .canvas, .scrolling => return error.Unsupported,
            };
            const previous = scene.automatic_layout;
            const previous_mode = prefs.compositor.desktop_mode;
            // The same real native policy used by Settings and the
            // workspace menu. Numbered native workspaces stay numbered.
            host.setNativeLayout(enabled);
            if (previous != enabled or (enabled and scene.automatic_layout_state == null)) c.desktop_repaint(scene);
            // The real scene pass allocates the split state. If it cannot
            // start, restore the effective mode rather than report success.
            if (scene.failed != 0 or (enabled and scene.automatic_layout_state == null)) {
                host.setNativeLayout(previous);
                if (host.preferences) |*current| current.compositor.desktop_mode = previous_mode;
                if (scene.failed == 0 and previous != enabled) c.desktop_repaint(scene);
                return error.Unavailable;
            }
            if (previous != enabled or previous_mode != args.mode)
                @import("native_settings.zig").changed(host);
        },
        .set_window_gap => |args| {
            const previous = prefs.compositor.window_gap;
            const before = prefs.compositor.windowGap();
            if (previous != null and previous.? == args.gap) return;
            prefs.compositor.window_gap = args.gap;
            if (before != args.gap) c.desktop_repaint(scene);
            if (scene.failed != 0) {
                if (host.preferences) |*current| current.compositor.window_gap = previous;
                return error.Unavailable;
            }
            @import("native_settings.zig").changed(host);
        },
        else => return error.Unsupported,
    }
}

pub fn dispatch(context: *anyopaque, caller: u64, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const seat = scene.seat orelse return error.Unavailable;
    if (action == .set_desktop_mode or action == .set_window_gap) {
        try temporaryLayout(host, scene, action);
        return .{ .ok = .handled };
    }
    if (action == .close_window) {
        const id = action.close_window.id;
        const target = @import("native_window.zig").closeTarget(scene, id) catch |err| return switch (err) {
            error.UnknownWindow => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id.?}) },
            else => err,
        };
        // A close request is not an unmap: the client may ask for
        // confirmation, ignore the request, or terminate later.
        c.window_close(target);
        return .{ .ok = .handled };
    }
    if (action == .focus_window) {
        const id = action.focus_window.id;
        return switch (c.seat_focus_window_id(seat, id)) {
            1 => .{ .ok = .handled },
            -1 => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id}) },
            else => error.Busy,
        };
    }
    const windows = @import("native_seat_windows.zig");
    switch (action) {
        .minimize_window => |args| try windows.ipcWindowAction(scene, args.id, .minimize),
        .restore_window => |args| try windows.ipcWindowAction(scene, args.id, .restore),
        .maximize_window => |args| try windows.ipcWindowAction(scene, args.id, .maximize),
        .fullscreen_window => |args| {
            // Classic currently treats output as advisory and toggles the
            // target on its present output. Retain that command contract.
            try windows.ipcWindowAction(scene, args.id, .fullscreen);
        },
        .switch_workspace => |args| try windows.ipcSwitchWorkspace(scene, args.workspace),
        .move_to_workspace => |args| try windows.ipcMoveWorkspace(scene, args.id, args.workspace),
        .set_workspace_layout => |args| {
            const split = if (args.layout) |layout| switch (layout) {
                .split => true,
                .floating => false,
                .scrolling => return error.Unsupported,
            } else true;
            try windows.ipcSetWorkspaceLayout(scene, args.workspace, split);
        },
        .tiling_action => |args| {
            const code: c_int = switch (args.action) {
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
                .consume_left, .consume_right, .cycle_column_width, .always_float_app, .always_tile_app, .forget_app_floating => return error.Unsupported,
            };
            try windows.ipcTiling(scene, args.id, code);
        },
        else => {},
    }
    switch (action) {
        .minimize_window, .restore_window, .maximize_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .set_workspace_layout, .tiling_action => return .{ .ok = .handled },
        else => {},
    }
    const point: Point = switch (action) {
        .move_cursor => |args| absolute(scene, args) catch |err| return .{ .err = switch (err) {
            error.UnknownOutput => try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{args.output.?}),
            error.InvalidCoordinates => "InvalidCoordinates: out of bounds",
            else => @errorName(err),
        } },
        .move_cursor_relative => |args| geometry.relative(.{ .x = c.wl_fixed_to_double(seat.*.x), .y = c.wl_fixed_to_double(seat.*.y) }, args.dx, args.dy),
        else => return error.Unsupported,
    };
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_warp(input, caller, point.x, point.y)) {
        0 => .{ .ok = .handled },
        -3 => error.Busy,
        else => error.Unavailable,
    };
}

pub fn key(context: *anyopaque, caller: u64, args: @FieldType(p.Action, "key")) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_key(input, caller, args.keycode, args.pressed)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidKey,
        -3 => error.Busy,
        -4 => error.KeyAlreadyHeld,
        -5 => error.KeyNotHeld,
        else => error.Unavailable,
    };
}

pub fn click(context: *anyopaque, caller: u64, code: u32) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_click(input, caller, code)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidButton,
        -3 => error.Busy,
        else => error.Unavailable,
    };
}

pub fn button(context: *anyopaque, caller: u64, args: @FieldType(p.Action, "pointer_button")) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_button(input, caller, args.button, args.pressed)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidButton,
        -3 => error.Busy,
        -4 => error.ButtonAlreadyHeld,
        -5 => error.ButtonNotHeld,
        else => error.Unavailable,
    };
}

pub fn buttonClose(context: *anyopaque, caller: u64) void {
    if (!@import("native_options").kms) return;
    const host = Host.from(context);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return);
    c.direct_input_test_button_close(input, caller);
}

pub fn revokeInvalid(host: *Host) void {
    if (fixture(host)) return;
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (scene.cancel_test_buttons) |cancel| cancel(scene.direct_input_owner, false);
    if (scene.cancel_test_keys) |cancel| cancel(scene.direct_input_owner, false);
}

pub fn keyClose(context: *anyopaque, caller: u64) void {
    if (!@import("native_options").kms) return;
    const host = Host.from(context);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return);
    c.direct_input_test_key_close(input, caller);
}

test {
    _ = @import("native_test_key_lease.zig");
    _ = @import("native_test_button_lease.zig");
}

test "native read IPC private motion resolves output-local coordinates without narrowing" {
    const t = std.testing;
    var scene: Server = .{};
    try t.expectError(error.NoOutput, absolute(&scene, .{ .x = 0, .y = 0 }));
    scene.head_count = 2;
    scene.heads[0].box = .{ .x = -800, .y = 10, .width = 800, .height = 400 };
    scene.heads[1].box = .{ .x = 0, .y = -100, .width = 600, .height = 500 };
    @memcpy(scene.heads[0].mode.name[0..1], "A");
    @memcpy(scene.heads[1].mode.name[0..1], "B");
    const primary = try absolute(&scene, .{ .x = 10, .y = 25 });
    try t.expectEqual(Point{ .x = -790, .y = 35 }, primary);
    const secondary = try absolute(&scene, .{ .x = 599, .y = 499, .output = "B" });
    try t.expectEqual(Point{ .x = 599, .y = 399 }, secondary);
    try t.expectError(error.InvalidCoordinates, absolute(&scene, .{ .x = 600, .y = 0, .output = "B" }));
    try t.expectError(error.InvalidCoordinates, absolute(&scene, .{ .x = -1, .y = 0, .output = "A" }));
    try t.expectError(error.UnknownOutput, absolute(&scene, .{ .x = 0, .y = 0, .output = "C" }));
}
