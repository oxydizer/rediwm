// Compare the dispatch's final layout to the rendered frame. History owns
// only values, never references to client resources or imported textures.
const std = @import("std");
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;
const Draw = c.struct_scene_draw;
const Image = c.pixman_image_t;
const Server = c.struct_server;
const View = c.struct_scene_view;

const rect = @import("native_damage_rect.zig");

pub export fn damage_local(box: Box, area: Box) Box {
    return rect.local(box, area);
}

pub export fn damage_include(bounds: *Box, box: Box) void {
    rect.include(bounds, box);
}

// Previous pixels are tightly packed per head. The new frame can cover
// multiple heads and therefore uses a different stride.
const Rows = struct {
    old: [*]const u32,
    pixels: [*]const u32,
    width: usize,
    stride: usize,

    fn equal(self: Rows, y: usize, start: usize, end: usize) bool {
        return c.memcmp(self.old + y * self.width + start, self.pixels + y * self.stride + start, (end - start) * @sizeOf(u32)) == 0;
    }
};

pub export fn output_damage(previous: [*c]const u32, image: *Image, box: Box, dirty: Box) Box {
    if (dirty.width == 0 or dirty.height == 0) return .{};
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    const offset = @as(usize, @intCast(box.y)) * stride + @as(usize, @intCast(box.x));
    const rows = Rows{ .old = previous, .pixels = c.pixman_image_get_data(image) + offset, .width = @intCast(box.width), .stride = stride };
    const start: usize = @intCast(dirty.x);
    const end: usize = @intCast(dirty.x + dirty.width);
    var top: usize = @intCast(dirty.y);
    var bottom: usize = @intCast(dirty.y + dirty.height);
    while (top < bottom and rows.equal(top, start, end)) top += 1;
    if (top == bottom) return .{};
    while (bottom > top + 1 and rows.equal(bottom - 1, start, end)) bottom -= 1;

    // Interior pixels cannot expand known bounds. Keep the full-row
    // memcmp fast path for equal edges outside the changed rectangle.
    var left = end;
    var right = start;
    for (top..bottom) |y| {
        const old = rows.old + y * rows.width;
        const pixels = rows.pixels + y * stride;
        if (left > start and (y == top or !rows.equal(y, start, left))) {
            var x = start;
            while (x < left and old[x] == pixels[x]) x += 1;
            left = x;
        }
        if (right < end and (y == top or !rows.equal(y, right, end))) {
            var x = end;
            while (x > right and old[x - 1] == pixels[x - 1]) x -= 1;
            right = x;
        }
        if (left == start and right == end) break;
    }
    return .{ .x = @intCast(left), .y = @intCast(top), .width = @intCast(right - left), .height = @intCast(bottom - top) };
}

pub export fn image_changed(data: ?*anyopaque, buffer: *c.struct_rediwm_buffer, _: [*c]const c.pixman_region32_t) void {
    const view: *View = @ptrCast(@alignCast(buffer.node.data orelse return));
    const server: *Server = @ptrCast(@alignCast(data.?));
    server.image_serial +%= 1;
    view.image_serial = server.image_serial;
    view.compared_serial = 0;
    view.upload_predecessor = false;
}

fn ownedPixels(image: ?*Image) bool {
    const pixels = image orelse return false;
    if (@hasDecl(c, "REDIWM_NATIVE_GPU")) {
        // DMA imports may still await an acquire point. Their CPU backing
        // is populated only when software rendering explicitly needs it.
        if (c.pixman_image_get_destroy_data(pixels)) |data| {
            const texture: *const c.struct_texture = @ptrCast(@alignCast(data));
            if (texture.buffer != null or texture.rendered) return false;
        }
    }
    return c.pixman_image_get_stride(pixels) == c.pixman_image_get_width(pixels) * 4;
}

// The pending attachment is software-readable like any owned image. It
// retains at most one successfully uploaded predecessor (never a chain).
fn dropPending(_: ?*Image, data: ?*anyopaque) callconv(.c) void {
    const texture: *c.struct_texture = @ptrCast(@alignCast(data.?));
    if (texture.upload_source != null) _ = c.pixman_image_unref(texture.upload_source);
    std.heap.c_allocator.destroy(texture);
}

fn preparePartial(previous: *Image, image: *Image, patch: Box) void {
    if (!@hasDecl(c, "REDIWM_NATIVE_GLES")) return;
    const flag = std.c.getenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD") orelse return;
    if (!std.mem.eql(u8, std.mem.span(flag), "1")) return;
    if (std.c.getenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD")) |retire| {
        if (std.mem.eql(u8, std.mem.span(retire), "1")) return;
    }
    if (c.pixman_image_get_destroy_data(image) != null) return;
    const prior: *const c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(previous) orelse return));
    if (prior.upload_context == null or prior.upload_source != null) return;
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    const patch_size = @as(i64, patch.width) * patch.height;
    // Limit CPU packing to 64 KiB and at most one quarter of the image.
    if (patch_size < 0 or patch_size > 16384 or patch_size * 4 > @as(i64, width) * height) return;
    const texture = std.heap.c_allocator.create(c.struct_texture) catch return;
    texture.* = .{ .upload_source = c.pixman_image_ref(previous), .upload_patch = patch };
    c.pixman_image_set_destroy_function(image, dropPending, texture);
}

// Globally unique revision IDs encode exact CPU-image ancestry. Unlike a
// view pointer or independent sequence numbers on two views, they cannot
// alias after a surface dies or after a shared image branches into two.
var next_retire_serial: u64 = 1;

fn prepareRetired(previous: ?*Image, image: *Image, compare: bool, patch: Box) void {
    if (!@hasDecl(c, "REDIWM_NATIVE_GLES")) return;
    const flag = std.c.getenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD") orelse return;
    if (!std.mem.eql(u8, std.mem.span(flag), "1") or c.pixman_image_get_destroy_data(image) != null) return;
    if (!ownedPixels(image) or next_retire_serial == 0) return;
    const format = c.pixman_image_get_format(image);
    if (format != c.PIXMAN_x8r8g8b8 and format != c.PIXMAN_a8r8g8b8) return;
    const texture = std.heap.c_allocator.create(c.struct_texture) catch return;
    texture.* = .{
        .retire_pending = true,
        .retire_serial = next_retire_serial,
        .retire_width = c.pixman_image_get_width(image),
        .retire_height = c.pixman_image_get_height(image),
        .retire_format = format,
    };
    next_retire_serial +%= 1;
    if (compare) {
        if (c.pixman_image_get_destroy_data(previous)) |data| {
            const prior: *c.struct_texture = @ptrCast(@alignCast(data));
            if (prior.retire_serial != 0 and prior.buffer == null and prior.image == null) {
                // Full/large damage cannot claim this predecessor. Avoid
                // creating a retirement fence for normal full redraws.
                const pixels = @as(i64, patch.width) * patch.height;
                if (pixels >= 0 and pixels <= 16384 and pixels * 4 <= @as(i64, texture.retire_width) * texture.retire_height)
                    prior.retire_requested = true;
                texture.retire_ancestors[0] = prior.retire_serial;
                texture.retire_deltas[0] = patch;
                for (1..texture.retire_ancestors.len) |i| {
                    texture.retire_ancestors[i] = prior.retire_ancestors[i - 1];
                    texture.retire_deltas[i] = prior.retire_deltas[i - 1];
                }
            }
        }
    }
    c.pixman_image_set_destroy_function(image, dropPending, texture);
}

pub export fn replace_image(view: *View, image: ?*Image) void {
    const previous = view.buffer.*.image;
    if (image == previous) return;
    const serial = view.image_serial;
    const compare = serial != 0 and ownedPixels(previous) and ownedPixels(image) and
        c.pixman_image_get_format(previous) == c.pixman_image_get_format(image) and
        c.pixman_image_get_width(previous) == c.pixman_image_get_width(image) and
        c.pixman_image_get_height(previous) == c.pixman_image_get_height(image);
    var upload_predecessor = false;
    if (compare) {
        if (@hasDecl(c, "REDIWM_NATIVE_GLES")) {
            if (c.pixman_image_get_destroy_data(previous)) |data| {
                const texture: *const c.struct_texture = @ptrCast(@alignCast(data));
                upload_predecessor = texture.uploaded and texture.buffer == null and texture.image == null and texture.name != 0;
            }
        }
        const box: Box = .{ .width = c.pixman_image_get_width(image), .height = c.pixman_image_get_height(image) };
        view.changed_pixels = output_damage(c.pixman_image_get_data(previous), image.?, box, box);
        if (@hasDecl(c, "REDIWM_NATIVE_GLES") and upload_predecessor and view.surface != null)
            preparePartial(previous.?, image.?, view.changed_pixels);
    }
    if (@hasDecl(c, "REDIWM_NATIVE_GLES") and view.surface != null) {
        if (image) |pixels| prepareRetired(previous, pixels, compare, view.changed_pixels);
    }
    c.rediwm_buffer_set_image(view.buffer, image);
    // Only the immediate predecessor can use this difference.
    if (compare) view.compared_serial = serial;
    view.upload_predecessor = upload_predecessor;
}

const State = struct {
    image: u64,
    smoke_phase: f32 = 0,
    content: c.struct_rediwm_content,
    source: c.struct_surface_layout,
    target: Box,
    frame_clip: c.struct_native_frame_clip,
    backdrop: c.struct_native_backdrop,
    width: i32,
    height: i32,
    color: c.struct_color_signal = .{},
    matrix: c.pixman_transform_t = .{},

    fn current(draw: *const Draw) State {
        const view: *View = draw.view;
        var state = State{ .image = view.image_serial, .smoke_phase = view.smoke_phase, .content = view.item.content, .source = draw.source, .target = draw.target, .frame_clip = draw.frame_clip, .backdrop = draw.backdrop, .width = view.item.width, .height = view.item.height };
        if (view.surface != null) {
            state.color = view.surface.*.color;
            state.matrix = view.surface.*.source_matrix;
        } else if (view.preview_source != null) {
            state.color = view.preview_source.*.color;
            state.matrix = view.preview_matrix;
        }
        return state;
    }

    fn sameLayout(self: *const State, draw: *const Draw) bool {
        const next = current(draw);
        return self.image != 0 and self.smoke_phase == next.smoke_phase and std.meta.eql(self.target, next.target) and std.meta.eql(self.frame_clip, next.frame_clip) and std.meta.eql(self.backdrop, next.backdrop) and
            self.width == next.width and self.height == next.height and
            c.memcmp(&self.source, &next.source, @sizeOf(c.struct_surface_layout)) == 0 and
            self.color.transfer == next.color.transfer and self.color.wide == next.color.wide and
            std.meta.eql(self.matrix.matrix, next.matrix.matrix) and c.rediwm_content_equal(&self.content, &next.content);
    }

    fn changedArea(self: *const State, draw: *const Draw, area: *Box) bool {
        const view: *View = draw.view;
        if (!self.sameLayout(draw)) return false;
        if (view.image_serial == self.image) return true;
        if (view.compared_serial != self.image) return false;
        if (view.changed_pixels.width == 0) return true;
        // A texture patch fans around an arc rather than translating linearly.
        if (draw.frame_clip.sector_height != 0) return false;
        // Only an aligned, untransformed crop permits exact translation.
        const box = self.content.src_box;
        const source = draw.source;
        const target = draw.target;
        if (self.content.transform != c.WL_OUTPUT_TRANSFORM_NORMAL or box.x != 0 or box.y != 0 or
            box.width != @as(f64, @floatFromInt(self.width)) or box.height != @as(f64, @floatFromInt(self.height)) or
            source.dest_width != target.width or source.dest_height != target.height) return false;
        var patch = damage_local(.{ .x = @intFromFloat(source.x), .y = @intFromFloat(source.y), .width = target.width, .height = target.height }, view.changed_pixels);
        patch.x += target.x;
        patch.y += target.y;
        damage_include(area, patch);
        return true;
    }
};

pub export fn full_frame(server: *const Server) Box {
    return .{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) };
}

pub export fn frame_damage(server: *Server) Box {
    const history = &server.draw_history;
    const count = server.draws.size / @sizeOf(Draw);
    const previous = history.size / @sizeOf(State);
    const bytes = count * @sizeOf(State);
    if (bytes > history.size and c.wl_array_add(history, bytes - history.size) == null) {
        server.full_repaint = true;
        return full_frame(server);
    }
    const draws: []const Draw = if (count == 0) &.{} else @as([*]const Draw, @ptrCast(@alignCast(server.draws.data.?)))[0..count];
    const old: []State = if (history.size == 0) &.{} else @as([*]State, @ptrCast(@alignCast(history.data.?)))[0..@max(count, previous)];
    var damage: Box = .{};
    if (server.full_repaint) {
        damage = full_frame(server);
    } else {
        // Leave common upper layers alone when a lower draw appears or disappears.
        var before = previous;
        var after = count;
        if (before != after) {
            while (before != 0 and after != 0 and old[before - 1].image == draws[after - 1].view.*.image_serial and
                old[before - 1].sameLayout(&draws[after - 1]))
            {
                before -= 1;
                after -= 1;
            }
        }
        for (0..@max(before, after)) |i| {
            if (i < before and i < after and old[i].changedArea(&draws[i], &damage)) continue;
            if (i < before) damage_include(&damage, old[i].target);
            if (i < after) damage_include(&damage, draws[i].target);
        }
    }
    for (draws, 0..) |*draw, i| old[i] = State.current(draw);
    history.size = bytes;
    server.full_repaint = false;
    if (comptime @hasDecl(@import("root"), "Host") and @hasDecl(c, "vulkan_start"))
        @import("native_shell.zig").sampleMove(server, &damage);
    return @import("native_backdrop.zig").expand(server, damage, null);
}

pub export fn draw_intersects(draw: *const Draw, area: Box) bool {
    if (draw.view != null and draw.view.*.preview_layer) {
        const view = draw.view;
        if (view.*.preview_source == null or view.*.buffer.*.image == null or view.*.buffer.*.image != view.*.preview_source.*.visual.buffer.*.image) return false;
    }
    return damage_local(draw.target, area).width > 0;
}
