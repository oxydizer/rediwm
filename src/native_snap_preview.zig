//! A noninteractive, compositor-owned edge-snap preview. One constant
//! premultiplied pixel; the scene and its ordinary damage history own sizing.
const std = @import("std");
const c = @import("native_scene");
const Server = c.struct_server;
const View = c.struct_scene_view;
const alloc = std.heap.c_allocator;

// Matches the desktop's default turquoise accent at 25 percent opacity.
// Premultiplied ARGB: every color channel is less than alpha.
const fill: u32 = 0x40183b35;

fn create(server: *Server) ?*View {
    const view = alloc.create(View) catch return null;
    view.* = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse {
        alloc.destroy(view);
        return null;
    };
    defer _ = c.pixman_image_unref(image);
    c.pixman_image_get_data(image)[0] = fill;
    // Software draws sample logical crop offsets; repeat the sole pixel.
    c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_NORMAL);
    view.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null) orelse {
        alloc.destroy(view);
        return null;
    };
    view.buffer.*.node.data = view;
    c.rediwm_node_set_enabled(&view.buffer.*.node, false);
    c.replace_image(view, image);
    c.rediwm_buffer_set_source(view.buffer, .{ .width = 1, .height = 1 });
    server.snap_preview_view = view;
    return view;
}

fn hide(server: *Server) void {
    if (server.snap_preview.kind == 0) return;
    server.snap_preview = .{};
    if (server.snap_preview_view != null) c.rediwm_node_set_enabled(&server.snap_preview_view.*.buffer.*.node, false);
}

pub export fn snap_preview_sync(server: *Server) void {
    if (server.locker != null or server.scene == null) return hide(server);
    const target = server.snap_preview_target orelse return hide(server);
    var candidate: c.struct_edge_snap = .{};
    if (!target(server, &candidate) or candidate.kind == 0 or candidate.box.width <= 0 or candidate.box.height <= 0)
        return hide(server);
    const view: *View = server.snap_preview_view orelse create(server) orelse return hide(server);
    c.rediwm_node_set_position(&view.buffer.*.node, candidate.box.x, candidate.box.y);
    c.rediwm_buffer_set_dest_size(view.buffer, candidate.box.width, candidate.box.height);
    c.rediwm_node_raise_to_top(&view.buffer.*.node);
    c.rediwm_node_set_enabled(&view.buffer.*.node, true);
    server.snap_preview = candidate;
}

pub export fn snap_preview_finish(server: *Server) void {
    const view: *View = server.snap_preview_view orelse return;
    server.snap_preview_view = null;
    server.snap_preview = .{};
    c.rediwm_node_destroy(&view.buffer.*.node);
    alloc.destroy(view);
}
