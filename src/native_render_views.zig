//! Native view clipping and software composition. These are the actual
//! scene frame operations, independent of event dispatch and frame pacing.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const View = c.struct_scene_view;
const Draw = c.struct_scene_draw;
const Box = c.struct_rediwm_snap;
const Image = c.pixman_image_t;
const Views = wl.Iterator(View, "link");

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
        const scaled_canvas = server.canvas_requested and server.canvas_zoom > 0 and server.canvas_zoom != 1;
        var source: c.struct_surface_layout = .{
            .width = @floatFromInt(if (scaled_canvas) view.item.width else box.width),
            .height = @floatFromInt(if (scaled_canvas) view.item.height else box.height),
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

pub fn composite(view: *View, target: ?*Image, source: Box, destination: Box) bool {
    if (@hasDecl(c, "gpu_materialize")) {
        if (!c.gpu_materialize(view.buffer.*.image)) return false;
    }
    const image = c.color_software(view) orelse return false;
    const matrix = if (view.surface != null) &view.surface.*.source_matrix else null;
    return c.output_blit(image, view.mask, target, matrix, source, destination);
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

pub export fn software_frame(server: *Server) void {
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
        const scaled_canvas = server.canvas_requested and server.canvas_zoom > 0 and server.canvas_zoom != 1;
        // Keep ordinary output replays and the existing non-Canvas path
        // on the integer C boundary. Only scaled Canvas requires a precise
        // fractional source crop; its destination remains rounded once.
        if (!scaled_canvas) {
            const source: Box = .{ .x = @trunc(layout.x), .y = @trunc(layout.y), .width = layout.dest_width, .height = layout.dest_height };
            if (composite(draw.view, output, source, draw.target)) continue;
        } else {
            const view = draw.view;
            if (@hasDecl(c, "gpu_materialize")) {
                if (!c.gpu_materialize(view.*.buffer.*.image)) return c.desktop_session_failed(server);
            }
            const image = c.color_software(view) orelse return c.desktop_session_failed(server);
            const matrix = if (view.*.surface != null) &view.*.surface.*.source_matrix else null;
            if (@import("native_output_math.zig").blitMapped(image, view.*.mask, output, matrix, draw.source, draw.target)) continue;
        }
        std.debug.print("native software composition failed\n", .{});
        return c.desktop_session_failed(server);
    }
}

pub export fn render_layout_scene(server: *Server) bool {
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
