const expect = @import("std").testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");

var colors: usize = 0;
var retired: usize = 0;
var destroyed: usize = 0;
export fn color_membership(_: *c.struct_surface) void {
    colors += 1;
}
export fn color_output_gone(_: *c.struct_output_head) void {
    retired += 1;
}
export fn wl_global_destroy(_: ?*c.struct_wl_global) void {
    destroyed += 1;
}

test "output membership isolates clients and retained bindings stay inert after slot reuse" {
    var server: c.struct_server = .{ .head_count = 2 };
    c.wl_list_init(&server.output_bindings);
    c.wl_list_init(&server.surfaces);
    const head = &server.heads[1];
    head.* = .{ .index = 1, .server = &server, .global = @ptrCast(&server) };
    c.wl_list_init(&head.logical_outputs);
    var s: c.struct_surface = .{ .server = &server, .base = h.entries[3].handle(), .fullscreen_head = head };
    s.visual.surface = &s;
    c.wl_list_insert(&server.surfaces, &s.link);
    s.base.*.client = @ptrCast(&s);
    defer for (1..6) |i| {
        h.entries[i] = .{};
    };
    for ([_]usize{ 1, 2, 4, 5 }) |i| {
        const entry = &h.entries[i];
        entry.resource.client = if (i == 2) @ptrCast(&server) else s.base.*.client;
        entry.data = if (i == 4) @ptrCast(&server.heads[0]) else @ptrCast(head);
        c.wl_list_insert(&server.output_bindings, &entry.resource.link);
    }
    colors = 0;
    retired = 0;
    destroyed = 0;
    h.events = @splat(0);
    c.output_membership(&s.visual, 2);
    c.output_membership(&s.visual, 2);
    try expect(h.events[c.WL_SURFACE_ENTER] == 2 and colors == 2);
    server.head_count = 1;
    c.output_remove_head(head);
    try expect(s.visual.outputs == 0 and s.fullscreen_head == null and head.global == null);
    try expect(h.events[c.WL_SURFACE_LEAVE] == 2 and colors == 3 and retired == 1 and destroyed == 1);
    try expect(h.entries[1].data == null and h.entries[2].data == null and h.entries[5].data == null);
    try expect(h.entries[4].data == @as(?*anyopaque, @ptrCast(&server.heads[0])));
    server.head_count = 2;
    head.global = @ptrCast(&server);
    c.output_membership(&s.visual, 3);
    try expect(h.events[c.WL_SURFACE_ENTER] == 3 and s.visual.outputs == 3);
    var detached: c.struct_scene_view = .{};
    c.output_membership(&detached, 1);
    try expect(detached.outputs == 1 and colors == 4);
}
