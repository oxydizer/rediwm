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

pub fn dispatch(context: *anyopaque, caller: u64, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const seat = scene.seat orelse return error.Unavailable;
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

/// Validate both endpoint coordinates in the selected output before any
/// synthetic event. The same private fixture/epoch guards are rechecked by
/// each subsequent step; a lost button lease is never fabricated again.
pub fn dragPrepare(context: *anyopaque, _: u64, args: @FieldType(p.Action, "drag")) !@import("ipc/native_drag_sequence.zig").Plan {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    const current = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (scene.direct_input_owner == null or scene.seat == null) return error.Unavailable;
    if (scene.cancel_test_buttons != null or scene.seat.*.buttons != 0 or scene.seat.*.grab.target != null) return error.Busy;
    if (args.button < 0x110 or args.button > 0x117) return error.InvalidButton;
    return .{
        .start = try absolute(scene, .{ .x = args.from_x, .y = args.from_y, .output = args.output }),
        .end = try absolute(scene, .{ .x = args.to_x, .y = args.to_y, .output = args.output }),
        .button = args.button,
        .epoch = current,
        .layout = scene.capture_layout_revision,
    };
}

pub fn dragStep(context: *anyopaque, caller: u64, plan: @import("ipc/native_drag_sequence.zig").Plan, step: u8) !void {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    if (try @import("native_ipc.zig").epoch(host) != plan.epoch) return error.Unavailable;
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (scene.capture_layout_revision != plan.layout) return error.Unavailable;
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    const sequence = @import("ipc/native_drag_sequence.zig");
    if (step > sequence.release) return error.InvalidRequest;
    if (step == 0) {
        // Warp and acquire in one dispatch. No other IPC caller can steal
        // the initial location before the press begins its real lease.
        if (scene.cancel_test_buttons != null) return error.Busy;
        if (c.direct_input_test_warp(input, caller, plan.start.x, plan.start.y) != 0) return error.Unavailable;
        return switch (c.direct_input_test_button(input, caller, plan.button, true)) {
            0 => {},
            -3, -4 => error.Busy,
            else => error.Unavailable,
        };
    }
    // Physical input, lock, focus/grab retirement or another reset may
    // end the exact lease. Stop instead of moving with a released button.
    if (scene.cancel_test_buttons == null) return error.Unavailable;
    if (step == sequence.release) {
        return switch (c.direct_input_test_button(input, caller, plan.button, false)) {
            0 => {},
            -3 => error.Busy,
            else => error.Unavailable,
        };
    }
    const point = plan.point(step);
    return switch (c.direct_input_test_warp(input, caller, point.x, point.y)) {
        0 => {},
        -3 => error.Busy,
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
