const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const Surface = c.struct_surface;
export fn tree_cancel(_: *Surface) void {}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

test "layer stretch and exclusive edge validation, focus, work area and output retirement" {
    h.globals = 0;
    h.errors = 0;
    var server: c.struct_server = .{ .publish = publish, .head_count = 1 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    c.wl_list_init(&server.stack);
    const head = &server.heads[0];
    head.server = &server;
    head.box = .{ .width = 800, .height = 600 };
    var tree: c.struct_rediwm_tree = .{};
    var buffer: c.struct_rediwm_buffer = .{ .image = @ptrCast(&server) };
    var surface: Surface = .{ .server = &server, .tree = &tree };
    surface.root = &surface;
    surface.visual.surface = &surface;
    surface.visual.buffer = &buffer;
    c.wl_list_insert(&server.surfaces, &surface.link);
    c.wl_list_insert(&server.stack, &surface.visual.link);
    h.entries[2].data = &surface;
    defer h.entries[2] = .{};
    try expect(c.layer_init(&server));
    h.bindings[0].?(null, &server, 5, 1);
    const manager = h.entries[1].requests(c.struct_zwlr_layer_shell_v1_interface);
    var namespace = "panel".*;
    manager.get_layer_surface.?(null, h.entries[1].handle(), 3, h.entries[2].handle(), null, 2, &namespace);
    namespace[0] = 'X'; // The request string is no longer owned by the role.
    try std.testing.expectEqualStrings("panel", surface.layer.*.namespace_name[0..surface.layer.*.namespace_len]);
    const role = h.entries[3].handle();
    const ops = h.entries[3].requests(c.struct_zwlr_layer_surface_v1_interface);
    try expect(server.layer_count == 1 and !c.layer_accepts_focus(&surface));
    ops.set_size.?(null, role, 0, 30);
    try expect(!c.layer_commit(&surface) and h.last_error == c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SIZE);
    ops.set_anchor.?(null, role, 13);
    ops.set_exclusive_edge.?(null, role, 2);
    try expect(!c.layer_commit(&surface) and h.last_error == c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE);
    ops.set_exclusive_edge.?(null, role, 0);
    ops.set_exclusive_zone.?(null, role, 30);
    ops.set_keyboard_interactivity.?(null, role, 1);
    try expect(c.layer_commit(&surface));
    var update: c.struct_update = .{ .layer = surface.layer.*.pending };
    c.layer_apply(&surface, &update);
    try expect(surface.phase == c.CONFIGURED and head.usable.y == 30 and head.usable.height == 570);
    try expect(c.layer_keyboard(&server) == &surface and c.layer_accepts_focus(&surface));
    const count = surface.serials.size;
    c.layer_arrange(&server, false);
    try expect(count != 0 and surface.serials.size == count);
    surface.pending = role;
    try expect(!c.layer_commit(&surface) and h.last_error == c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE);
    surface.pending = null;
    c.layer_output_gone(head);
    try expect(surface.layer.*.head == null);
    try std.testing.expectEqualStrings("panel", surface.layer.*.namespace_name[0..surface.layer.*.namespace_len]);
    ops.set_size.?(null, role, 45, 45);
    try expect(surface.layer.*.pending.request.height == 30);
    c.wl_resource_destroy(role);
    try expect(surface.layer == null and server.layer_count == 0 and head.usable.height == 600);
    c.wl_resource_destroy(h.entries[1].handle());
}
