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
const views_render = @import("native_render_views.zig");
const frame_clip = @import("native_frame_clip.zig");
comptime {
    _ = views_render;
}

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

fn ownOpacity(view: *const View) f32 {
    return if (view.peeked) view.own_opacity else view.item.content.opacity;
}

fn belongsTo(view: *const View, window: *c.struct_surface) bool {
    var surface = view.surface;
    if (surface == null or surface.*.root != window or ownOpacity(view) == 0) return false;
    while (surface.*.parent != null) surface = surface.*.parent;
    return surface == window;
}

// Capture only this window's committed content and subsurfaces. Sampling
// the output here would include occluders, shell controls and popups.
export fn compose_window(window: *c.struct_surface, target: ?*Image, box: Box) bool {
    var views = Views.init(&window.server.*.stack);
    while (views.next()) |view| {
        if (!belongsTo(view, window)) continue;
        if (!frame_clip.supported(view.item.clip) or (view.item.clip != null and view.item.clip.*.sector.radii[1] != 0)) return false;
        const x = @as(i64, view.box.x) - box.x;
        const y = @as(i64, view.box.y) - box.y;
        const width = view.box.width;
        const height = view.box.height;
        if (x >= box.width or y >= box.height or x <= -@as(i64, width) or y <= -@as(i64, height)) continue;
        const source: Box = .{ .width = width, .height = height };
        const drawn = view.item.content.opacity;
        view.item.content.opacity = ownOpacity(view);
        defer view.item.content.opacity = drawn;
        if (!views_render.composite(view, target, source, .{ .x = @intCast(x), .y = @intCast(y), .width = width, .height = height }, frame_clip.translate(frame_clip.logical(view.item.clip), box.x, box.y))) return false;
    }
    return true;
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
    @import("native_band.zig").traceGap(server);
    if (server.idle_probe != null) {
        server.idle_renders +|= 1;
        if (server.damage.width != 0) server.idle_damaged +|= 1;
    }
    const direct = if (server.render_direct) |scanout| scanout(server) else false;
    if (!direct and server.damage.width != 0 and !renderer.frame(server)) {
        // Only this renderer can draw a Cover Flow row. Lay the switcher out
        // without it before the first frame of the other one.
        if (server.switcher_lost) |lost| {
            server.switcher_lost = null;
            lost(server.seat);
            server.full_repaint = true;
            return repaint(server);
        }
        views_render.software_frame(server);
    }
    // A callback, cursor, capture or lock can still need publication.
    if (server.failed != 0) return;
    if (server.switcher_frame) |row| row(server.seat, c.ROW_DRAWN, 0);
    if (server.publish.?(server)) return c.schedule_callbacks(server);
    perror("publish native output");
    c.desktop_session_failed(server);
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
    @import("native_snap_preview.zig").snap_preview_sync(server);
    if (server.drag_icon != null) c.rediwm_node_raise_to_top(&server.drag_icon.*.tree.*.node);
    if (server.tab_ghost != null) c.rediwm_node_raise_to_top(&server.tab_ghost.*.buffer.*.node);
    c.tree_stack(server);
    if (!views_render.render_layout_scene(server)) return c.desktop_session_failed(server);
    @import("native_auto_layout.zig").paint(server);
    c.cull_covered(server);
    if (server.ime_order == null) c.capture_sync(server);
    const pair = @import("native_pair_presentation.zig");
    const had_pair = pair.active(server);
    if (server.sync_focus) |sync| sync(server.seat);
    // Focus validation can retire a grab during scene synchronization. Do
    // not publish its visually staged strips with an already-retired input
    // lease. Rebuild once in this same dispatch; never request another tick.
    if (had_pair and !pair.active(server)) {
        c.tree_stack(server);
        if (!views_render.render_layout_scene(server)) return c.desktop_session_failed(server);
        c.cull_covered(server);
        if (server.sync_focus) |sync| sync(server.seat);
        if (server.ime_order == null) c.capture_sync(server);
    }
    @import("native_auto_layout.zig").follow(server);
    // IME candidates belong to the *confirmed* focused text field. Resolve
    // them after focus and surface geometry, before rendering or capture.
    // The second bounded pass also retires a popup hidden by focus sync.
    if (server.ime_order) |order| {
        for (0..2) |pass| {
            if (!order(server)) break;
            if (server.drag_icon != null) c.rediwm_node_raise_to_top(&server.drag_icon.*.tree.*.node);
            if (server.tab_ghost != null) c.rediwm_node_raise_to_top(&server.tab_ghost.*.buffer.*.node);
            c.tree_stack(server);
            if (!views_render.render_layout_scene(server)) return c.desktop_session_failed(server);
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
