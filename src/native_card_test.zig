//! Standalone linked replay. The seat owns a minimized window with an
//! applied subsurface. Its disabled scene tree cannot contribute screen pixels.
const std = @import("std");
const c = @import("native_scene");
const Graphics = @import("native_gles.zig").Graphics;
const Card = @import("native_preview.zig").RetainedCard;
const assert = std.debug.assert;
comptime {
    _ = @import("native_conversion.zig");
    _ = @import("native_output_geometry.zig");
}

fn image(s: *c.struct_surface, color: u32) void {
    const b = c.rediwm_buffer_create_bound(s.tree, null, null);
    s.visual.buffer = b;
    const pixels = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 32, 32, null, 0);
    @memset(c.pixman_image_get_data(pixels)[0..1024], color);
    c.rediwm_buffer_set_image(b, pixels);
    _ = c.pixman_image_unref(pixels);
    c.rediwm_buffer_set_source(b, .{ .width = 32, .height = 32 });
    c.rediwm_buffer_set_dest_size(b, 32, 32);
}

fn pixel(x: i32, y: i32, expected: [4]u8) void {
    var p: [4]u8 = undefined;
    c.glReadPixels(x, y, 1, 1, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &p);
    std.debug.print("{d},{d}: {any}\n", .{ x, y, p });
    for (p, expected) |a, b| assert(@abs(@as(i32, a) - b) <= 3);
}

fn paint(g: *Graphics, card: *Card, server: *c.struct_server, lease: *bool) bool {
    c.glClearColor(0, 0, 0, 0);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    return g.drawRetained(card, server, lease, 7, &.{
        .left = -56,
        .right = -8,
        .left_top = 16,
        .left_bottom = 32,
        .right_top = 8,
        .right_bottom = 40,
        .width = 32,
        .height = 32,
        .vanish = 0.5,
        .opacity = 0.8,
        .reflection = 0.3,
        .reflection_gap = 0.012,
        .reflection_depth = 0.5,
        .radius = 4,
    }, @splat(0), 1.5, -64, 0, 0, .{ .x = 20, .width = 76, .height = 96 });
}

fn polygonReplay(g: *Graphics, original: c.struct_scene_draw) void {
    const ui = @import("ui");
    const clips = @import("native_frame_clip.zig");
    var cache: ui.window_shape.FrameOutlineCache = .{};
    // All four corners inside; a convex-only coverage shortcut would miss the notch.
    const text = "0 0, -0 0, -0 -0, 0 -0, 0 20, 12 20, 12 12, 0 12";
    const outline = ui.chrome_frame.Outline.init(9, cache.frame(.windowed, true, text, 32, 32, 1));
    const poly = outline.polygon.?;
    const spec: c.struct_rediwm_clip_spec = .{ .width = 32, .height = 32, .radii = outline.radii, .poly_count = @intCast(poly.count), .poly = poly.points };
    const clip = c.rediwm_clip_resolve(.{ .scale = 1 }, -32, -16, &spec);
    assert(clips.supported(&clip));
    assert(c.rediwm_clip_distance(&clip, -26, 0) > 0);
    assert(c.rediwm_clip_distance(&clip, -16, 0) < 0);
    for ([_]i32{ 32, 48 }) |side| {
        const head: c.struct_output_head = .{ .box = .{ .x = -32, .y = -16, .width = 32, .height = 32 }, .pixels = .{ .x = 7, .width = side, .height = side } };
        var draw = original;
        draw.target.width = side;
        draw.target.height = side;
        draw.frame_clip = clips.translate(clips.physical(&clip, &head), 7, 0);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        assert(g.paint(&draw, true));
        const y = @divTrunc(side, 2);
        pixel(6, y, .{ 0, 0, 0, 0 });
        pixel(y, y, .{ 86, 4, 4, 128 });
        const box: c.struct_rediwm_snap = .{ .width = side, .height = side };
        assert(!clips.filled(draw.frame_clip, box));
        const mask = clips.newMask(draw.frame_clip, box, 0.5).?;
        defer _ = c.pixman_image_unref(mask);
        const stride: usize = @intCast(c.pixman_image_get_stride(mask));
        const data: [*]const u8 = @ptrCast(c.pixman_image_get_data(mask));
        var pixels: [48 * 48 * 4]u8 = undefined;
        c.glReadPixels(0, 0, side, side, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &pixels);
        const n: usize = @intCast(side);
        const scale = @as(f64, @floatFromInt(side)) / 32;
        for (0..n) |row| for (0..n) |col| {
            const x = (@as(f64, @floatFromInt(col)) + 0.5) / scale - 32;
            const py = (@as(f64, @floatFromInt(row)) + 0.5) / scale - 16;
            const expected: u8 = if (c.rediwm_clip_distance(&clip, x, py) <= 0) 128 else 0;
            assert(data[row * stride + col] == expected);
            assert(pixels[4 * (row * n + col) + 3] == expected);
        };
    }
}

export fn replay() void {
    var g: Graphics = .{ .width = 96, .height = 96, .context = c.eglGetCurrentContext() };
    var seat: c.struct_seat = .{ .active = true };
    var server: c.struct_server = .{ .scene = c.rediwm_scene_create(null, null), .seat = &seat, .graphics = @ptrCast(&g) };
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    c.wl_list_init(&server.surfaces);
    var resource: u64 = 0;
    var root: c.struct_surface = .{ .server = &server, .map_id = 7, .top = @ptrCast(&resource), .base = @ptrCast(&resource), .minimized = true };
    c.wl_list_init(&root.children);
    c.wl_list_insert(server.surfaces.prev, &root.link);
    root.tree = c.rediwm_tree_create(&server.scene.*.tree);
    image(&root, 0xffff0000);
    // 32 logical pixels at 1.5x. The shared shaped program must
    // grade this draw without leaking its uniforms into previews.
    const v = &root.visual;
    v.item.width = 32;
    v.item.height = 32;
    v.item.content.src_box = .{ .width = 32, .height = 32 };
    const appearance = @import("native_inactive.zig");
    root.appearance_id = root.map_id;
    root.frame_opacity = 0.5;
    root.frame_dim = 0.2;
    v.item.content.opacity = 1;
    appearance.apply(v, &root);
    assert(v.item.content.opacity == 0.5);
    const draw: c.struct_scene_draw = .{ .view = v, .source = .{ .width = 32, .height = 32 }, .target = .{ .width = 48, .height = 48 } };
    c.glScissor(0, 0, 96, 96);
    c.glClearColor(0, 0, 0, 0);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    assert(g.paint(&draw, true));
    var rgba: [4]u8 = undefined;
    c.glReadPixels(30, 30, 1, 1, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &rgba);
    std.debug.print("inactive GLES {any}\n", .{rgba});
    assert(std.mem.eql(u8, &rgba, &.{ 86, 4, 4, 128 }));
    const dst = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 48, 48, null, 0);
    defer _ = c.pixman_image_unref(dst);
    const mask = c.pixman_image_create_solid_fill(&.{ .alpha = 32768 });
    defer _ = c.pixman_image_unref(mask);
    assert(@import("native_grade.zig").blit(v, v.buffer.*.image, mask, dst, .{ .width = 32, .height = 32 }, .{ .width = 48, .height = 48 }));
    const argb = c.pixman_image_get_data(dst)[30 * 48 + 30];
    std.debug.print("inactive Pixman {x}\n", .{argb});
    assert(argb == 0x80560404);
    polygonReplay(&g, draw);
    var popup: c.struct_surface = .{ .parent = &root };
    popup.visual.surface = &popup;
    popup.visual.item.content.opacity = 1;
    appearance.apply(&popup.visual, &root);
    assert(popup.visual.item.content.opacity == 1 and popup.visual.item.content.dim_brightness == 0);
    v.preview_layer = true;
    v.item.content.opacity = 1;
    appearance.apply(v, &root);
    assert(v.item.content.opacity == 1 and v.item.content.dim_brightness == 0);
    v.preview_layer = false;
    var child: c.struct_surface = .{ .server = &server, .base = root.base, .subsurface = root.base, .parent = &root };
    c.wl_list_init(&child.children);
    c.wl_list_insert(root.children.prev, &child.pending_link);
    child.tree = c.rediwm_tree_create(root.tree);
    image(&child, 0x80000080);
    c.rediwm_node_set_position(&child.tree.*.node, 16, 16);
    c.rediwm_node_set_enabled(&root.tree.*.node, false);
    var card: Card = .{};
    defer card.deck.deinit();
    var lease = true;
    // Two real retained windows overlap. The shallower one must win,
    // and a late refusal must also erase the earlier successful draw.
    var back: c.struct_surface = .{ .server = &server, .map_id = 9, .top = root.top, .base = root.base };
    c.wl_list_init(&back.children);
    c.wl_list_insert(server.surfaces.prev, &back.link);
    back.tree = c.rediwm_tree_create(&server.scene.*.tree);
    image(&back, 0xff00ff00);
    var fbo: c.GLuint = 0;
    var tex: c.GLuint = 0;
    c.glGenTextures(1, &tex);
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, 96, 96, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glGenFramebuffers(1, &fbo);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
    var row: c.struct_native_card_row = .{ .used = 2 };
    row.ids[0] = 7;
    row.ids[1] = 9;
    const depths = [_]f32{ 0, 1 };
    c.card_insert(&row.order, &depths, 0, 0);
    c.card_insert(&row.order, &depths, 1, 1);
    row.cards[0] = .{ .left = 24, .right = 72, .left_top = 12, .left_bottom = 60, .right_top = 12, .right_bottom = 60, .width = 48, .height = 48, .opacity = 1, .vanish = 0.5 };
    row.cards[1] = row.cards[0];
    row.cards[1].left = 4;
    assert(g.stageRow(&card, &server, &lease, &row, 1, 0, 0, fbo));
    pixel(14, 30, .{ 0, 255, 0, 255 });
    pixel(35, 30, .{ 255, 0, 0, 255 });
    pixel(60, 45, .{ 127, 0, 128, 255 });
    row.ids[0] = 99;
    assert(!g.stageRow(&card, &server, &lease, &row, 1, 0, 0, fbo));
    pixel(14, 30, .{ 0, 0, 0, 0 });
    assert(card.deck.active == 0 and g.card_target.texture == 0);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    c.glDeleteFramebuffers(1, &fbo);
    c.glDeleteTextures(1, &tex);
    c.wl_list_remove(&back.link);
    c.rediwm_node_destroy(&back.tree.*.node);
    assert(paint(&g, &card, &server, &lease));
    assert(card.deck.active == 2 and !card.deck.root.?.node.enabled);
    pixel(17, 36, .{ 0, 0, 0, 0 });
    pixel(26, 42, .{ 204, 0, 0, 204 });
    pixel(70, 46, .{ 102, 0, 102, 204 });
    pixel(70, 61, .{ 22, 0, 22, 44 });
    c.rediwm_buffer_set_dest_size(root.visual.buffer, 64, 32);
    root.visual.image_serial += 1;
    root.minimized = false;
    assert(paint(&g, &card, &server, &lease));
    pixel(79, 46, .{ 204, 0, 0, 204 });
    root.map_id = 8;
    assert(!paint(&g, &card, &server, &lease) and card.deck.active == 0 and g.card_target.texture == 0);
    root.map_id = 7;
    assert(paint(&g, &card, &server, &lease));
    server.capture_suspended = true;
    assert(!paint(&g, &card, &server, &lease));
    server.capture_suspended = false;
    server.locker = @ptrCast(&resource);
    assert(!paint(&g, &card, &server, &lease));
    server.locker = null;
    lease = false;
    assert(!paint(&g, &card, &server, &lease));
    lease = true;
    assert(paint(&g, &card, &server, &lease));
    server.graphics = null;
    assert(!paint(&g, &card, &server, &lease));
    server.graphics = @ptrCast(&g);
    assert(paint(&g, &card, &server, &lease));
    c.wl_list_remove(&root.link);
    c.rediwm_node_destroy(&root.tree.*.node);
    assert(card.draws[0].view.*.preview_source == null and card.draws[1].view.*.preview_source == null);
    assert(!paint(&g, &card, &server, &lease));
    pixel(70, 46, .{ 0, 0, 0, 0 });
    c.glDeleteProgram(g.card_program.id);
    c.glDeleteProgram(g.shaped.id);
    if (g.sectors[0].id != 0) c.glDeleteProgram(g.sectors[0].id);
    assert(c.glGetError() == c.GL_NO_ERROR);
}

// Unused entry points of the linked renderer must never reach DMA or
// ordinary scene traversal during this offscreen replay.
export fn dma_start(_: *c.struct_server, _: ?*c.struct_graphics) ?*c.struct_dma_formats {
    @trap();
}
export fn dma_finish(_: ?*c.struct_dma_formats) void {
    @trap();
}
export fn dma_offer(_: ?*c.struct_dma_formats, _: u32, _: u64) bool {
    @trap();
}
export fn dma_publish_sampled(_: *c.struct_server, _: c_int, _: c_int, _: [*]const *c.pixman_image_t, _: usize) bool {
    @trap();
}
export fn draw_intersects(_: *const c.struct_scene_draw, _: c.struct_rediwm_snap) bool {
    @trap();
}
export fn full_frame(_: *const c.struct_server) c.struct_rediwm_snap {
    @trap();
}
export fn dma_hold_sampled(_: *c.struct_server, _: c_int, _: [*c]const ?*c.pixman_image_t, _: usize) bool {
    @trap();
}
