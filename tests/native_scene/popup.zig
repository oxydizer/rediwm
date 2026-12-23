const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const Surface = c.struct_surface;
const R = [*c]c.struct_wl_resource;
export fn resource_gone(_: R) void {}
var idle: c.wl_event_loop_idle_func_t = null;
var idle_data: ?*anyopaque = null;
export fn wl_event_loop_add_idle(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_idle_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    idle = callback;
    idle_data = data;
    return @ptrCast(data);
}
fn allow(_: [*c]Surface, _: R, serial: u32) callconv(.c) bool {
    return serial == 17;
}

test "positioner placement matches C across anchors, gravity, constraints and queued parent geometry" {
    var tree: c.struct_rediwm_tree = .{};
    var server: c.struct_server = .{};
    server.heads[0].box = .{ .width = 100, .height = 80 };
    var parent: Surface = .{ .server = &server, .tree = &tree, .top = h.entries[1].handle() };
    var child: Surface = .{};
    child.popup.parent = &parent;
    const rules = &child.popup.rules;
    rules.* = .{ .width = 65, .height = 47, .anchor_rect = .{ .x = 15, .y = 6, .width = 27, .height = 17 }, .dx = 3, .dy = 2 };
    var queued: c.struct_window_configure = .{ .serial = 42, .box = .{ .x = 34, .y = 39, .width = 87, .height = 60 }, .edges = 5 };
    parent.serials = .{ .data = &queued, .size = @sizeOf(@TypeOf(queued)) };
    var hash: u64 = 0;
    for ([_]u32{ 0, 42 }) |serial| {
        rules.parent_serial = serial;
        rules.parent_width = 70;
        rules.parent_height = 49;
        for (0..9) |a| {
            rules.anchor = @intCast(a);
            for (0..9) |g| {
                rules.gravity = @intCast(g);
                for (0..64) |flags| {
                    rules.adjustments = @intCast(flags);
                    const box = c.popup_placement(&child);
                    try expect(box.width > 0 and box.height > 0);
                    for ([_]i32{ box.x, box.y, box.width, box.height }) |v| hash = hash *% 31 +% @as(u32, @bitCast(v));
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 10541569430774413744), hash);
}

test "popup rules are copied, grab requires topmost ownership and dismissal detaches before idle" {
    const scene = c.rediwm_scene_create(null, null);
    defer c.rediwm_scene_destroy(scene);
    var server: c.struct_server = .{ .scene = scene, .allow_popup = allow };
    c.wl_list_init(&server.popups);
    var parent: Surface = .{ .tree = c.rediwm_tree_create(&scene.*.tree), .server = &server, .top = h.entries[1].handle() };
    var child: Surface = .{ .tree = c.rediwm_tree_create(&scene.*.tree), .server = &server, .shell = h.entries[1].handle() };
    h.entries[1].version = 6;
    h.entries[2].data = &parent;
    h.entries[3].data = &child;
    h.entries[3].version = 6;
    defer for (1..6) |i| {
        h.entries[i] = .{};
    };
    const pos = h.entries[4].handle();
    c.create_positioner(null, child.shell, 4);
    defer c.wl_resource_destroy(pos);
    const ops = h.entries[4].requests(c.struct_xdg_positioner_interface);
    ops.set_size.?(null, pos, 10, 20);
    c.get_popup(null, h.entries[3].handle(), 5, h.entries[2].handle(), pos);
    try expect(!child.constructed and h.last_error == c.XDG_WM_BASE_ERROR_INVALID_POSITIONER);
    ops.set_anchor_rect.?(null, pos, 0, 0, 5, 5);
    c.get_popup(null, h.entries[3].handle(), 5, h.entries[2].handle(), pos);
    ops.set_size.?(null, pos, 44, 55);
    try expect(child.popup.rules.width == 10 and child.tree.*.node.parent == parent.tree);
    const popup = h.entries[5].requests(c.struct_xdg_popup_interface);
    popup.grab.?(null, child.popup.resource, null, 17);
    try expect(c.popup_grab(&server) == &child);
    popup.grab.?(null, child.popup.resource, null, 17);
    try expect(h.last_error == c.XDG_POPUP_ERROR_INVALID_GRAB);
    c.popup_close_children(&parent);
    try expect(c.popup_grab(&server) == null and child.popup.parent == null and child.tree.*.node.parent == &scene.*.tree and child.popup.dismiss != null);
    idle.?(idle_data);
    try expect(child.popup.dismiss == null);
    c.wl_resource_destroy(child.popup.resource);
}
