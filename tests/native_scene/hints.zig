// The real request tables: hints wait for a commit, end with their object,
// and an object without a surface is inert.
const std = @import("std");
const c = @import("native_scene");
const f = @import("protocols.zig");
const expect = std.testing.expect;
const e = &f.entries;

test "content hints are pending state, one object each, and inert without a surface" {
    f.globals = 0;
    f.errors = 0;
    defer for (e) |*item| {
        item.* = .{};
    };
    var server: c.struct_server = .{};
    var surface: c.struct_surface = .{};
    e[2].data = &surface;
    try expect(c.init_hints(&server) and f.globals == 2);
    f.bindings[0].?(null, null, 1, 0);
    f.bindings[1].?(null, null, 1, 1);
    const tearing = e[0].requests(c.struct_wp_tearing_control_manager_v1_interface).get_tearing_control.?;
    const content = e[1].requests(c.struct_wp_content_type_manager_v1_interface).get_surface_content_type.?;
    tearing(null, e[0].handle(), 3, e[2].handle());
    content(null, e[1].handle(), 4, e[2].handle());
    tearing(null, e[0].handle(), 5, e[2].handle());
    try expect(f.errors == 1 and f.last_error == c.WP_TEARING_CONTROL_MANAGER_V1_ERROR_TEARING_CONTROL_EXISTS);
    content(null, e[1].handle(), 5, e[2].handle());
    try expect(f.errors == 2 and f.last_error == c.WP_CONTENT_TYPE_MANAGER_V1_ERROR_ALREADY_CONSTRUCTED);
    const hint = e[3].requests(c.struct_wp_tearing_control_v1_interface).set_presentation_hint.?;
    const kind = e[4].requests(c.struct_wp_content_type_v1_interface).set_content_type.?;
    hint(null, e[3].handle(), c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    kind(null, e[4].handle(), c.WP_CONTENT_TYPE_V1_TYPE_GAME);
    try expect(surface.pending_hints.tearing and surface.pending_hints.content == c.WP_CONTENT_TYPE_V1_TYPE_GAME);
    try expect(!surface.hints.tearing and surface.hints.content == 0);
    // Ending the object is a change for the next commit too, and frees the place.
    surface.hints = surface.pending_hints;
    c.destroy_request(null, e[3].handle());
    c.destroy_request(null, e[4].handle());
    try expect(!surface.pending_hints.tearing and surface.pending_hints.content == 0 and surface.hints.tearing);
    tearing(null, e[0].handle(), 3, e[2].handle());
    content(null, e[1].handle(), 4, e[2].handle());
    try expect(f.errors == 2);
    // The surface went first.
    e[3].data = null;
    e[4].data = null;
    hint(null, e[3].handle(), c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    kind(null, e[4].handle(), c.WP_CONTENT_TYPE_V1_TYPE_VIDEO);
    c.destroy_request(null, e[3].handle());
    c.destroy_request(null, e[4].handle());
    try expect(!surface.pending_hints.tearing and surface.pending_hints.content == 0);
}
