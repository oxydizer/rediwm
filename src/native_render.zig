// Resolve the scene into clipped draws, then publish one frame per dispatch
// through the direct path, the GPU renderer or software composition.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const View = c.struct_scene_view;
const Draw = c.struct_scene_draw;
const Box = c.struct_rediwm_snap;
const Image = c.pixman_image_t;
const Views = wl.Iterator(View, "link");

extern fn perror(message: [*:0]const u8) void;

pub const renderer = if (@hasDecl(c, "gles_start")) struct {
    pub const start = c.gles_start;
    pub const finish = c.gles_finish;
    const frame = c.gles_frame;
} else if (@hasDecl(c, "vulkan_start")) struct {
    pub const start = c.vulkan_start;
    pub const finish = c.vulkan_finish;
    const frame = c.vulkan_frame;
} else struct {
    pub fn start(_: *Server) ?*c.struct_graphics {
        return null;
    }
    pub fn finish(_: ?*c.struct_graphics) void {}
    fn frame(_: *Server) bool {
        return false;
    }
};

// One draw for each output that a view touches, cropped to that output.
fn layoutView(server: *Server, view: *View) bool {
    view.visible_outputs = 0;
    c.output_membership(view, c.output_intersections(server, view));
    if (view.item.content.opacity == 0) return true;
    const box = view.box;
    for (server.heads[0..server.head_count], 0..) |*head, i| {
        if (view.outputs & @as(u32, 1) << @intCast(i) == 0) continue;
        const x = @max(box.x, head.box.x);
        const y = @max(box.y, head.box.y);
        const crop: c.struct_surface_crop = .{
            .x = x - box.x,
            .y = y - box.y,
            .width = head.box.x + head.box.width - x,
            .height = head.box.y + head.box.height - y,
        };
        var source: c.struct_surface_layout = .{
            .width = @floatFromInt(box.width),
            .height = @floatFromInt(box.height),
            .dest_width = box.width,
            .dest_height = box.height,
        };
        var no_region: c.pixman_region32_t = undefined;
        c.pixman_region32_init(&no_region);
        defer c.pixman_region32_fini(&no_region);
        if (!c.surface_layout_apply(&source, crop, &no_region)) continue;
        const draw: *Draw = @ptrCast(@alignCast(c.wl_array_add(&server.draws, @sizeOf(Draw)) orelse return false));
        draw.* = .{
            .view = view,
            .head = @intCast(i),
            .source = source,
            .target = c.output_pixels(head, .{ .x = x, .y = y, .width = source.dest_width, .height = source.dest_height }),
        };
    }
    return true;
}

fn composite(view: *View, target: ?*Image, source: Box, destination: Box) bool {
    if (@hasDecl(c, "gpu_materialize")) {
        if (!c.gpu_materialize(view.buffer.*.image)) return false;
    }
    const image = c.color_software(view) orelse return false;
    const matrix = if (view.surface != null) &view.surface.*.source_matrix else null;
    return c.output_blit(image, view.mask, target, matrix, source, destination);
}

fn belongsTo(view: *const View, window: *c.struct_surface) bool {
    var surface = view.surface;
    if (surface == null or surface.*.root != window or view.item.content.opacity == 0) return false;
    while (surface.*.parent != null) surface = surface.*.parent;
    return surface == window;
}

// Capture only this window's committed content and subsurfaces. Sampling
// the output here would include occluders, shell controls and popups.
export fn compose_window(window: *c.struct_surface, target: ?*Image, box: Box) bool {
    var views = Views.init(&window.server.*.stack);
    while (views.next()) |view| {
        if (!belongsTo(view, window)) continue;
        const x = @as(i64, view.box.x) - box.x;
        const y = @as(i64, view.box.y) - box.y;
        const width = view.box.width;
        const height = view.box.height;
        if (x >= box.width or y >= box.height or x <= -@as(i64, width) or y <= -@as(i64, height)) continue;
        const source: Box = .{ .width = width, .height = height };
        if (!composite(view, target, source, .{ .x = @intCast(x), .y = @intCast(y), .width = width, .height = height })) return false;
    }
    return true;
}

fn clear(image: ?*Image, area: Box) void {
    if (area.width <= 0 or area.height <= 0) return;
    const pixels = c.pixman_image_get_data(image);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    const left: usize = @intCast(area.x);
    const top: usize = @intCast(area.y);
    for (top..top + @as(usize, @intCast(area.height))) |y| {
        @memset(pixels[y * stride + left ..][0..@intCast(area.width)], 0xff000000);
    }
}

export fn software_frame(server: *Server) void {
    const output = server.output;
    var area = server.damage;
    var clip: c.pixman_region32_t = undefined;
    c.pixman_region32_init_rect(&clip, area.x, area.y, @intCast(area.width), @intCast(area.height));
    const clipped = c.pixman_image_set_clip_region32(output, &clip) != 0;
    c.pixman_region32_fini(&clip);
    defer _ = c.pixman_image_set_clip_region32(output, null);
    if (!clipped) {
        _ = c.pixman_image_set_clip_region32(output, null);
        server.damage = c.full_frame(server);
        area = server.damage;
    }
    clear(output, area);
    const count = server.draws.size / @sizeOf(Draw);
    if (count == 0) return;
    const draws: [*]const Draw = @ptrCast(@alignCast(server.draws.data));
    for (draws[0..count]) |*draw| {
        if (!c.draw_intersects(draw, area)) continue;
        const layout = &draw.source;
        const source: Box = .{ .x = @trunc(layout.x), .y = @trunc(layout.y), .width = layout.dest_width, .height = layout.dest_height };
        if (composite(draw.view, output, source, draw.target)) continue;
        std.debug.print("native software composition failed\n", .{});
        return c.desktop_session_failed(server);
    }
}

// Intermediate layouts within one dispatch may briefly hide a window. Only
// discard feedback once its committed image really misses a frame.
fn discardHidden(server: *Server) void {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.visual.visible_outputs == 0 and c.wl_list_empty(&surface.feedback) == 0) c.discard_feedback(&surface.feedback);
    }
}

fn render(data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    server.render_idle = null;
    if (server.defer_render) |postponed| if (postponed(server)) return;
    if (server.failed != 0 or server.publish == null) return;
    discardHidden(server);
    server.damage = c.frame_damage(server);
    if (server.idle_probe != null) {
        server.idle_renders +|= 1;
        if (server.damage.width != 0) server.idle_damaged +|= 1;
    }
    const direct = if (server.render_direct) |scanout| scanout(server) else false;
    if (!direct and server.damage.width != 0 and !renderer.frame(server)) software_frame(server);
    // A callback, cursor, capture or lock can still need publication.
    if (server.failed != 0) return;
    if (server.publish.?(server)) return c.schedule_callbacks(server);
    perror("publish native output");
    c.desktop_session_failed(server);
}

fn layoutScene(server: *Server) bool {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.root != null) continue;
        surface.visual.visible_outputs = 0;
        c.output_membership(&surface.visual, 0);
    }
    server.draws.size = 0;
    var views = Views.init(&server.stack);
    while (views.next()) |view| if (!layoutView(server, view)) return false;
    return true;
}

export fn repaint(server: *Server) void {
    if (server.causal_origin) |observe| {
        const site = server.causal_origin_site;
        const detail = server.causal_origin_detail;
        // Consume before layout can synchronously trigger another repaint.
        server.causal_origin_site = 0;
        server.causal_origin_detail = 0;
        if (server.failed == 0 and server.publish != null) observe(server, site, detail);
    }
    if (server.failed != 0 or server.publish == null) return;
    if (server.causal_repaint) |observe| observe(server);
    if (server.idle_probe != null) server.idle_repaints +|= 1;
    c.popup_refresh(server);
    if (server.layer_count != 0) c.layer_order(server);
    c.desktop_order(server);
    if (server.drag_icon != null) c.rediwm_node_raise_to_top(&server.drag_icon.*.tree.*.node);
    c.tree_stack(server);
    if (!layoutScene(server)) return c.desktop_session_failed(server);
    @import("native_auto_layout.zig").desktop_layout_sync(server);
    c.cull_covered(server);
    if (server.ime_order == null) c.capture_sync(server);
    if (server.sync_focus) |sync| sync(server.seat);
    // IME candidates belong to the *confirmed* focused text field. Resolve
    // them after focus and surface geometry, before rendering or capture.
    // The second bounded pass also retires a popup hidden by focus sync.
    if (server.ime_order) |order| {
        for (0..2) |pass| {
            if (!order(server)) break;
            if (server.drag_icon != null) c.rediwm_node_raise_to_top(&server.drag_icon.*.tree.*.node);
            c.tree_stack(server);
            if (!layoutScene(server)) return c.desktop_session_failed(server);
            c.cull_covered(server);
            if (pass == 0) if (server.sync_focus) |sync| sync(server.seat);
        }
        c.capture_sync(server);
    }
    // Input and output membership follow every applied commit. Only the
    // final visible state in this dispatch needs an output buffer.
    if (!server.batch_frames) return render(server);
    if (server.render_idle != null) return;
    server.render_idle = c.wl_event_loop_add_idle(c.wl_display_get_event_loop(server.display), render, server);
    if (server.render_idle == null) c.desktop_session_failed(server);
}
