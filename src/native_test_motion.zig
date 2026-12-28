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
    if (action == .focus_window) {
        const id = action.focus_window.id;
        return switch (c.seat_focus_window_id(seat, id)) {
            1 => .{ .ok = .handled },
            -1 => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id}) },
            else => error.Busy,
        };
    }
    if (action == .click_widget or action == .hover_widget) {
        const inspect = @import("native_ipc_inspect.zig");
        if (host.bar.activeMenu() != .none or host.bar.notices.pointer != null) return error.Busy;
        const path = if (action == .click_widget) action.click_widget.path else action.hover_widget.path;
        const at = if (action == .click_widget) action.click_widget.at else action.hover_widget.at;
        if (!std.math.isFinite(at.x) or !std.math.isFinite(at.y) or at.x < 0 or at.y < 0 or at.x >= 1 or at.y >= 1) return error.InvalidCoordinates;
        // Only explicitly identified real interactive taskbar controls.
        const tree = try inspect.widgets(host, scene, allocator, "taskbar");
        const node = for (tree.widgets[1..]) |entry| {
            if (entry.path != null and std.mem.eql(u8, entry.path.?, path)) break entry;
        } else return error.UnknownWidget;
        if (node.is_disabled or !node.visible or !(std.mem.eql(u8, node.role, "button") or std.mem.eql(u8, node.role, "chip"))) return error.Unsupported;
        const box = node.global_box orelse return error.UnknownWidget;
        const x = box.x + @as(i32, @intFromFloat(at.x * @as(f64, @floatFromInt(box.width))));
        const y = box.y + @as(i32, @intFromFloat(at.y * @as(f64, @floatFromInt(box.height))));
        const target = try inspect.hit(host, scene, allocator, .{ .x = x, .y = y });
        if (target.widget == null or !std.mem.eql(u8, target.widget.?, path)) return error.WidgetOccluded;
        const owner = scene.direct_input_owner orelse return error.Unavailable;
        const inputs = try @import("native_direct_input.zig").inspectInput(owner, allocator);
        if (inputs.has_active_sequence) return error.Busy;
        const input: *c.struct_direct_input = @ptrCast(owner);
        if (c.direct_input_test_warp(input, caller, @floatFromInt(x), @floatFromInt(y)) != 0) return error.Unavailable;
        _ = try @import("native_ipc.zig").epoch(host);
        const now = try inspect.hit(host, scene, allocator, .{ .x = x, .y = y });
        if (!seat.*.panel_hover or seat.*.hover != null or now.widget == null or !std.mem.eql(u8, now.widget.?, path)) return error.WidgetOccluded;
        if (action == .click_widget) {
            const code = action.click_widget.button orelse 0x110;
            if (code != 0x110 and !(code == 0x111 and std.mem.eql(u8, node.role, "chip")) and !(code == 0x112 and std.mem.eql(u8, path, "taskbar/volume"))) return error.InvalidButton;
            if (c.direct_input_test_click(input, caller, code) != 0) return error.Unavailable;
        }
        const result = p.WidgetPointResult{ .point = .{ .x = x, .y = y }, .x = x, .y = y };
        return .{ .ok = if (action == .click_widget) .{ .click_widget = result } else .{ .hover_widget = result } };
    }
    if (action == .scroll) {
        if (action.scroll.finger) return error.Unsupported;
        const owner = scene.direct_input_owner orelse return error.Unavailable;
        try @import("native_direct_input.zig").inspectScroll(owner, action.scroll.dx, action.scroll.dy);
        return .{ .ok = .handled };
    }
    if (action == .drag) {
        const args = action.drag;
        const start = try absolute(scene, .{ .x = args.from_x, .y = args.from_y, .output = args.output });
        const end = try absolute(scene, .{ .x = args.to_x, .y = args.to_y, .output = args.output });
        if (args.button < 0x110 or args.button > 0x117) return error.InvalidButton;
        const owner = scene.direct_input_owner orelse return error.Unavailable;
        const state = try @import("native_direct_input.zig").inspectInput(owner, allocator);
        if (state.has_active_sequence) return error.Busy;
        const input: *c.struct_direct_input = @ptrCast(owner);
        if (c.direct_input_test_warp(input, caller, start.x, start.y) != 0 or c.wl_fixed_to_double(seat.*.x) != start.x or c.wl_fixed_to_double(seat.*.y) != start.y) return error.Unavailable;
        if (c.direct_input_test_button(input, caller, args.button, true) != 0) return error.Unavailable;
        errdefer c.direct_input_test_button_close(input, caller);
        _ = try @import("native_ipc.zig").epoch(host);
        if (c.direct_input_test_warp(input, caller, end.x, end.y) != 0 or c.wl_fixed_to_double(seat.*.x) != end.x or c.wl_fixed_to_double(seat.*.y) != end.y) return error.Unavailable;
        _ = try @import("native_ipc.zig").epoch(host);
        if (c.direct_input_test_button(input, caller, args.button, false) != 0) return error.Unavailable;
        return .{ .ok = .handled };
    }
    if (action == .key_press or action == .type_text) {
        const owner = scene.direct_input_owner orelse return error.Unavailable;
        try @import("native_direct_input.zig").inspectType(owner, caller, if (action == .key_press) action.key_press.key else action.type_text.text, action == .key_press);
        return .{ .ok = .handled };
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
    if (@import("native_options").kms) @import("native_test_gesture.zig").revokeInvalid(host);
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
