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
const frame_clip = @import("native_frame_clip.zig");
const Views = wl.Iterator(View, "link");
const pair = @import("native_pair_presentation.zig");
const geometry = @import("native_model_geometry.zig");

// One draw for each output that a view touches, cropped to that output.
fn layoutView(server: *Server, view: *View) bool {
    view.visible_outputs = 0;
    c.output_membership(view, c.output_intersections(server, view));
    if (view.item.content.opacity == 0 or !frame_clip.supported(view.item.clip)) return true;
    const box = view.box;
    var clipping: ?Box = null;
    if (view.surface) |surface| if (pair.plan(surface)) |p| {
        clipping = geometry.fromModel(geometry.toModel(box).intersection(p.retained) orelse return true);
    };
    const visible = clipping orelse box;
    for (server.heads[0..server.head_count], 0..) |*head, i| {
        if (view.outputs & @as(u32, 1) << @intCast(i) == 0) continue;
        const x = @max(visible.x, head.box.x);
        const y = @max(visible.y, head.box.y);
        const crop: c.struct_surface_crop = .{
            .x = x - box.x,
            .y = y - box.y,
            .width = if (clipping != null) @min(head.box.x + head.box.width, visible.x + visible.width) - x else head.box.x + head.box.width - x,
            .height = if (clipping != null) @min(head.box.y + head.box.height, visible.y + visible.height) - y else head.box.y + head.box.height - y,
        };
        const scaled_canvas = server.canvas_requested and view.item.scale != 1;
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
            .frame_clip = frame_clip.physical(view.item.clip, head),
        };
    }
    return true;
}

pub fn composite(view: *View, target: ?*Image, source: Box, destination: Box, shape: frame_clip.Shape) bool {
    if (view.preview_layer and (view.preview_source == null or view.buffer.*.image == null or view.buffer.*.image != view.preview_source.*.visual.buffer.*.image)) return true;
    if (@hasDecl(c, "gpu_materialize")) {
        if (!c.gpu_materialize(view.buffer.*.image)) return false;
    }
    const preview = view.preview_source;
    const image = c.color_software(if (preview != null) &preview.*.visual else view) orelse return false;
    const matrix = if (view.surface != null) &view.surface.*.source_matrix else null;
    var mask = view.mask;
    const generated = !frame_clip.filled(shape, destination);
    const fade = !generated and view.surface == null and mask == null and view.item.content.opacity < 1;
    if (generated) mask = frame_clip.newMask(shape, destination, view.item.content.opacity) orelse return false else if (fade) mask = solid(view.item.content.opacity) orelse return false;
    defer if (generated or fade) {
        _ = c.pixman_image_unref(mask);
    };
    if (preview != null) {
        // The ordinary window and preview share a Pixman image. Use the
        // preview's own crop transform for this draw and always restore the
        // source's matrix, including failure paths and equal-size draws.
        if (c.pixman_image_set_transform(image, &view.preview_matrix) == 0) return false;
        defer _ = c.pixman_image_set_transform(image, &preview.*.source_matrix);
        return c.output_blit(image, mask, target, &view.preview_matrix, source, destination);
    }
    if (view.physical_raster)
        return @import("native_shell_raster.zig").blit(image, mask, target, source, destination, view.item.width, view.item.height);
    return c.output_blit(image, mask, target, matrix, source, destination);
}

fn solid(opacity: f32) ?*Image {
    const color: c.pixman_color_t = .{ .red = 0, .green = 0, .blue = 0, .alpha = @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 65535)) };
    return c.pixman_image_create_solid_fill(&color);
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
        const scaled_canvas = server.canvas_requested and draw.view.*.item.scale != 1;
        // Keep ordinary output replays and the existing non-Canvas path
        // on the integer C boundary. Only scaled Canvas requires a precise
        // fractional source crop; its destination remains rounded once.
        if (!scaled_canvas) {
            const source: Box = .{ .x = @trunc(layout.x), .y = @trunc(layout.y), .width = layout.dest_width, .height = layout.dest_height };
            if (composite(draw.view, output, source, draw.target, draw.frame_clip)) continue;
        } else {
            const view = draw.view;
            if (@hasDecl(c, "gpu_materialize")) {
                if (!c.gpu_materialize(view.*.buffer.*.image)) return c.desktop_session_failed(server);
            }
            const image = c.color_software(view) orelse return c.desktop_session_failed(server);
            const matrix = if (view.*.surface != null) &view.*.surface.*.source_matrix else null;
            var mask = view.*.mask;
            const generated = !frame_clip.filled(draw.frame_clip, draw.target);
            if (generated) mask = frame_clip.newMask(draw.frame_clip, draw.target, view.*.item.content.opacity) orelse return c.desktop_session_failed(server);
            defer if (generated) { _ = c.pixman_image_unref(mask); };
            if (@import("native_output_math.zig").blitMapped(image, mask, output, matrix, draw.source, draw.target)) continue;
        }
        std.debug.print("native software composition failed\n", .{});
        return c.desktop_session_failed(server);
    }
}

pub export fn render_layout_scene(server: *Server) bool {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        surface.preview_visible_outputs = 0;
        if (surface.root != null) continue;
        surface.visual.visible_outputs = 0;
        c.output_membership(&surface.visual, 0);
    }
    server.draws.size = 0;
    var views = Views.init(&server.stack);
    while (views.next()) |view| if (!layoutView(server, view)) return false;
    @import("native_band.zig").refreshHighlights(server);
    return true;
}
