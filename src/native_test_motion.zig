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

pub fn dispatch(context: *anyopaque, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const seat = scene.seat orelse return error.Unavailable;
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
    if (!c.direct_input_test_warp(input, point.x, point.y)) return error.Unavailable;
    return .{ .ok = .handled };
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
