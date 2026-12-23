const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const Mode = c.struct_output_mode;

comptime {
    if (@hasDecl(c, "xwm_refresh_scale")) @export(&refreshScale, .{ .name = "xwm_refresh_scale" });
}
var refreshes: usize = 0;
fn refreshScale(_: *c.struct_server) callconv(.c) void {
    refreshes += 1;
}

fn setup(server: *c.struct_server) void {
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.output_bindings);
    h.globals = 0;
    h.errors = 0;
    h.events = @splat(0);
}

fn finish(server: *c.struct_server) void {
    _ = c.output_layout(server, null, 0);
    if (server.output != null) _ = c.pixman_image_unref(server.output);
}

test "layout packs scanout, places unpinned heads and rejects bad modes without side effects" {
    var server: c.struct_server = .{};
    setup(&server);
    defer finish(&server);
    refreshes = 0;
    var modes = [_]Mode{
        .{ .width = 150, .height = 90, .scale = 180 },
        .{ .width = 100, .height = 200, .x = -300, .y = -20, .positioned = true, .transform = c.WL_OUTPUT_TRANSFORM_90 },
        .{ .width = 64, .height = 32, .scale = 120 },
    };
    modes[2].name[0] = 'X';
    try expect(c.output_layout(&server, &modes, 3));
    try expect(server.head_count == 3 and h.globals == 3 and server.full_repaint);
    const heads = &server.heads;
    // The pinned head swaps axes and starts the automatic row.
    try expect(std.meta.eql(heads[1].box, .{ .x = -300, .y = -20, .width = 200, .height = 100 }));
    try expect(std.meta.eql(heads[0].box, .{ .x = -100, .y = -20, .width = 100, .height = 60 }));
    try expect(std.meta.eql(heads[2].box, .{ .x = 0, .y = -20, .width = 64, .height = 32 }));
    try expect(std.meta.eql(server.logical, .{ .x = -300, .y = -20, .width = 364, .height = 100 }));
    try expect(heads[0].pixels.x == 0 and heads[1].pixels.x == 150 and heads[2].pixels.x == 350);
    try expect(c.pixman_image_get_width(server.output) == 414 and c.pixman_image_get_height(server.output) == 100);
    try expect(heads[1].mode.scale == 120 and heads[1].index == 1 and heads[2].mode.name[1] == 0);
    try std.testing.expectEqualStrings("NATIVE-2", std.mem.sliceTo(&heads[1].mode.name, 0));

    if (@hasDecl(c, "xwm_refresh_scale")) try expect(refreshes == 1);

    const image = server.output;
    server.full_repaint = false;
    const bad = [_]Mode{
        .{ .width = 0, .height = 5 },
        .{ .width = 5, .height = c.MAX_SIDE + 1 },
        .{ .width = 5, .height = 5, .transform = 8 },
        .{ .width = 5, .height = 5, .positioned = true, .x = std.math.maxInt(i32) / 256 - 4 },
        .{ .width = 5, .height = 5, .positioned = true, .y = std.math.minInt(i32) / 256 - 1 },
    };
    for (&bad) |*mode| try expect(!c.output_layout(&server, mode, 1));
    // Distant pinned heads bound a gap larger than the logical raster.
    const far = [_]Mode{
        .{ .width = 5, .height = 5, .positioned = true },
        .{ .width = 5, .height = 5, .positioned = true, .x = 8000, .y = 8000 },
    };
    const large: [3]Mode = @splat(.{ .width = c.MAX_SIDE, .height = c.MAX_SIDE });
    try expect(!c.output_layout(&server, &far, 2) and !c.output_layout(&server, &large, 3));
    try expect(!c.output_layout(&server, &modes, c.MAX_HEADS + 1));
    try expect(server.head_count == 3 and server.output == image and !server.full_repaint and heads[1].box.x == -300);

    // An equal framebuffer is retained and existing globals keep their slot.
    try expect(c.output_layout(&server, &modes, 3) and server.output == image and h.globals == 3);
    try expect(c.output_layout(&server, null, 0) and server.head_count == 0 and server.output == image);
    try expect(heads[0].global == null and heads[1].global == null and heads[2].global == null);
}

test "windows follow monitor identity, fall back to primary and keep restore bounds relative" {
    var server: c.struct_server = .{};
    setup(&server);
    defer finish(&server);
    const scene = c.rediwm_scene_create(null, null);
    defer c.rediwm_scene_destroy(scene);
    var modes = [_]Mode{
        .{ .width = 100, .height = 100, .identity = 11 },
        .{ .width = 200, .height = 100, .identity = 22 },
    };
    try expect(c.output_layout(&server, &modes, 2));
    var buffer: c.struct_rediwm_buffer = .{};
    var windows: [2]c.struct_surface = @splat(.{});
    for (&windows, 0..) |*win, i| {
        win.server = &server;
        win.tree = c.rediwm_tree_create(&scene.*.tree);
        win.visual.buffer = &buffer;
        win.visual.surface = win;
        c.wl_list_init(&win.color_feedback);
        win.map_id = i + 1;
        win.top = h.entries[1].handle();
        win.visual.primary = 1;
        win.window.geometry = .{ .x = 5, .y = 6, .width = 30, .height = 20 };
        win.restore = .{ .x = 120, .y = 10, .width = 30, .height = 20 };
        c.rediwm_node_set_position(&win.tree.*.node, 110, 40);
        c.wl_list_insert(&server.surfaces, &win.link);
    }
    const floating = &windows[0];
    const full = &windows[1];
    full.fullscreen = true;
    // Exchange monitor order. The floating window moves with identity 22.
    std.mem.swap(Mode, &modes[0], &modes[1]);
    try expect(c.output_layout(&server, &modes, 2));
    try expect(floating.visual.primary == 0 and floating.tree.*.node.x == 10 and floating.tree.*.node.y == 40);
    try expect(floating.restore.x == 20 and floating.restore.y == 10);
    try expect(full.tree.*.node.x == 110 and full.restore.x == 20);
    // Both slots changed identity, so both globals were replaced.
    try expect(h.globals == 4);
    // Removing the owner clamps a window outside the remaining monitor.
    c.rediwm_node_set_position(&floating.tree.*.node, 150, 40);
    try expect(c.output_layout(&server, &modes[1], 1));
    try expect(floating.tree.*.node.x == -5 and floating.tree.*.node.y == 40 and server.head_count == 1);
    // With no identity, positions belong to the caller.
    c.rediwm_node_set_position(&floating.tree.*.node, 70, 7);
    modes[0].identity = 0;
    try expect(c.output_layout(&server, &modes, 1));
    try expect(floating.tree.*.node.x == 70);
}

test "output binding follows version, reports membership once and refreshes on layout" {
    var server: c.struct_server = .{};
    setup(&server);
    defer finish(&server);
    const mode: Mode = .{ .width = 100, .height = 50 };
    try expect(c.output_layout(&server, &mode, 1));
    var surface: c.struct_surface = .{ .server = &server, .base = h.entries[2].handle() };
    h.entries[2] = .{};
    surface.visual.outputs = 1;
    c.wl_list_init(&surface.color_feedback);
    c.wl_list_insert(&server.surfaces, &surface.link);
    for (1..5) |version| {
        h.events = @splat(0);
        h.bindings[0].?(null, &server.heads[0], @intCast(version), 3);
        const v2: u32 = @intFromBool(version >= 2);
        const v4: u32 = @intFromBool(version >= 4);
        try std.testing.expectEqualSlices(u32, &.{ 1, 1, v2, v2, v4, v4 }, h.events[0..6]);
        try expect(c.output_layout(&server, &mode, 1));
        try expect(h.events[0] == 2 and h.events[1] == 2 and h.events[2] == 2 * v2 and h.events[4] == v4);
        c.destroy_request(null, h.entries[3].handle());
        try expect(c.wl_list_empty(&server.output_bindings) != 0);
    }
    h.bindings[0].?(null, &server.heads[0], 4, 99);
    try expect(h.errors == 1 and c.wl_list_empty(&server.output_bindings) != 0);
}
