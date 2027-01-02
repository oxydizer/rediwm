// Record one frame: upload changed client images, draw every visible view
// and hand the result to a DMA-BUF target or copy it back for Pixman.
const std = @import("std");
const c = @import("native_scene");
const mapping = @import("native_texture_mapping.zig");
const frame_clip = @import("native_frame_clip.zig");
const backdrop = @import("native_backdrop.zig");
const vulkan = @import("native_vulkan.zig");
const memory = @import("native_vulkan_memory.zig");
const dma = @import("native_vulkan_dma.zig");
const Graphics = vulkan.Graphics;
const Fault = vulkan.Fault;
const check = vulkan.check;
const Slot = memory.Slot;
const Imported = dma.Imported;
const Box = c.struct_rediwm_snap;
const Pixels = ?*c.pixman_image_t;
const Shaped = c.struct_shaped_uniforms;
const Encode = c.struct_encode_uniforms;
const BlurStep = c.struct_blur_uniforms;

pub fn attachment(image: Pixels) ?*c.struct_texture {
    return @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image)));
}

fn side(value: c_int) u32 {
    return @intCast(value);
}

fn imageBarrier(commands: c.VkCommandBuffer, from: c.VkPipelineStageFlags, to: c.VkPipelineStageFlags, barrier: *const c.VkImageMemoryBarrier) void {
    c.vkCmdPipelineBarrier(commands, from, to, 0, 0, null, 0, null, 1, barrier);
}

// SHM snapshots and desktop rasters are immutable. A retained reference
// makes identity safe even if the allocator recycles the previous address.
// Geometry and opacity still get a fresh uniform block on every draw.
fn upload(gpu: *Graphics, slot: *Slot, pixels: Pixels, offset: *u64) Fault!void {
    if (slot.source == pixels) return;
    const width = side(c.pixman_image_get_width(pixels));
    const height = side(c.pixman_image_get_height(pixels));
    try memory.resizeTexture(gpu, &slot.texture, width, height);
    const commands = gpu.commands;
    var barrier: c.VkImageMemoryBarrier = .{
        .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .oldLayout = c.VK_IMAGE_LAYOUT_UNDEFINED,
        .newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .dstAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT,
        .image = slot.texture.handle,
        .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .subresourceRange = memory.color_range,
    };
    imageBarrier(commands, c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, c.VK_PIPELINE_STAGE_TRANSFER_BIT, &barrier);
    const copy: c.VkBufferImageCopy = .{
        .bufferOffset = offset.*,
        .imageSubresource = memory.color_layers,
        .imageExtent = .{ .width = width, .height = height, .depth = 1 },
    };
    const source: [*]const u8 = @ptrCast(c.pixman_image_get_data(pixels));
    const stride: usize = @intCast(c.pixman_image_get_stride(pixels));
    const row = @as(usize, width) * 4;
    for (0..height) |y| {
        @memcpy(gpu.mapped[@intCast(offset.*)..][0..row], source + y * stride);
        offset.* += row;
    }
    c.vkCmdCopyBufferToImage(commands, gpu.staging, barrier.image, barrier.newLayout, 1, &copy);
    barrier.oldLayout = barrier.newLayout;
    barrier.newLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    barrier.srcAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT;
    barrier.dstAccessMask = c.VK_ACCESS_SHADER_READ_BIT;
    imageBarrier(commands, c.VK_PIPELINE_STAGE_TRANSFER_BIT, c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, &barrier);
    if (slot.source) |old| _ = c.pixman_image_unref(old);
    slot.source = c.pixman_image_ref(pixels);
}

fn bindSets(gpu: *Graphics, sets: *[2]c.VkDescriptorSet, image: c.VkImageView, sampler: c.VkSampler, uniforms: u64, length: u64) Fault!void {
    const info: c.VkDescriptorSetAllocateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = gpu.descriptors,
        .descriptorSetCount = gpu.sets.len,
        .pSetLayouts = &gpu.sets,
    };
    try check(gpu.deviceResult(c.vkAllocateDescriptorSets(gpu.device, &info, sets)), "vkAllocateDescriptorSets");
    const texture: c.VkDescriptorImageInfo = .{ .sampler = sampler, .imageView = image, .imageLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
    const buffer: c.VkDescriptorBufferInfo = .{ .buffer = gpu.staging, .offset = uniforms, .range = length };
    var writes: [3]c.VkWriteDescriptorSet = undefined;
    for (writes[0..2], 0..) |*write, i| write.* = .{
        .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = sets[0],
        .dstBinding = @intCast(i),
        .descriptorCount = 1,
        .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
        .pImageInfo = &texture,
    };
    writes[2] = .{
        .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = sets[1],
        .descriptorCount = 1,
        .descriptorType = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
        .pBufferInfo = &buffer,
    };
    c.vkUpdateDescriptorSets(gpu.device, writes.len, &writes, 0, null);
}

fn polarLinear(item: *const c.struct_scene_draw) bool {
    return item.frame_clip.sector_height != 0 and item.view.*.item.content.filter_mode == c.REDIWM_FILTER_BILINEAR;
}

// Planning and binding must agree on exactly which uploads occupy staging.
// A modifier's filtering features can differ from optimal tiling.
fn drawable(gpu: *Graphics, item: *const c.struct_scene_draw, damage: Box) bool {
    if (!c.draw_intersects(item, damage)) return false;
    const shape = item.frame_clip;
    if (shape.sector_height == 0) return true;
    if (!item.view.*.preview_layer or !frame_clip.sector(shape) or !(shape.sector_height > 0) or
        !std.math.isFinite(shape.sector_height) or !std.math.isFinite(shape.sector_border)) return false;
    if (!polarLinear(item)) return true;
    return filterable(gpu, item.view.*.buffer.*.image);
}

fn filterable(gpu: *Graphics, image: Pixels) bool {
    const texture = attachment(image) orelse return gpu.upload_linear;
    const imported = Imported.from(texture.image) orelse return false;
    return imported.linear_filter;
}

pub fn polarReady(raw: [*c]c.struct_server, image: Pixels) callconv(.c) bool {
    const server: *c.struct_server = raw;
    const gpu = Graphics.from(server.graphics) orelse return false;
    if (gpu.disabled or image == null or !filterable(gpu, image)) return false;
    const format = c.pixman_image_get_format(image);
    if (format != c.PIXMAN_a8r8g8b8 and format != c.PIXMAN_x8r8g8b8) return false;
    _ = vulkan.polarSampler(gpu) catch return false;
    for ([_]bool{ false, true }) |convert| {
        _ = pipelineFor(gpu, convert, true, false) catch return false;
        for (server.heads[0..server.head_count]) |*head| {
            if (head.hdr_white == 0) continue;
            if (gpu.linear_pass == null) return false;
            _ = pipelineFor(gpu, convert, true, true) catch return false;
            break;
        }
    }
    return true;
}

fn selectPipeline(gpu: *Graphics, convert: bool, sector: bool) Fault!c.VkPipeline {
    return pipelineFor(gpu, convert, sector, gpu.hdr_white != 0);
}
fn pipelineFor(gpu: *Graphics, convert: bool, sector: bool, hdr: bool) Fault!c.VkPipeline {
    var flags: c_uint = if (convert) c.SHADER_CLIENT_COLOR else 0;
    if (hdr) flags |= c.SHADER_LINEAR;
    var pipeline = if (hdr) (if (convert) &gpu.linear_color else &gpu.linear) else (if (convert) &gpu.converted else &gpu.pipeline);
    if (sector) {
        const index: usize = @as(usize, @intFromBool(convert)) + 2 * @as(usize, @intFromBool(hdr));
        pipeline = &gpu.sectors[index];
        flags |= c.SHADER_POLY;
    }
    if (pipeline.* == null) try gpu.buildPipeline(if (hdr) gpu.linear_pass else gpu.pass, c.SHADER_SHAPED, flags, true, pipeline);
    return pipeline.*;
}

// A null owner is the original standalone tail-strip replay only.
pub const Submission = struct {
    mesh: *const c.struct_rediwm_ribbon,
    box: Box,
    owner: ?usize = null,
    controls: Pixels = null,
    map_id: u64 = 0,
};

// Resolve only against this frame. A below-parent subsurface may precede
// the root. Damage culling happens later and must not change this index.
fn moveAnchor(items: []const c.struct_scene_draw, id: u64, decorated: ?*const c.struct_move_perimeter) Fault!usize {
    var first: ?usize = null;
    var found = false;
    var group: ?*const c.struct_surface = null;
    for (items, 0..) |*item, i| {
        const view: *const c.struct_scene_view = item.view;
        const surface: *const c.struct_surface = view.surface orelse continue;
        const root: *c.struct_surface = surface.root orelse continue;
        if (root.map_id != id) continue;
        if (item.head != 0 or root.root != root or root.tab_hidden or root.layer_role or
            root.fullscreen or root.maximized or root.minimized or root.tile != 0 or root.automatic_box.width != 0 or
            view != &surface.visual or view.preview_layer or view.passive or
            (group != null and group.? != root)) return error.Vulkan;
        group = root;
        if (first == null) first = i;
        if (surface == root) {
            if (found) return error.Vulkan;
            found = true;
        }
    }
    if (!found) return error.Vulkan;
    const layer = decorated orelse return first.?;

    // Chrome, backing, and shadow leaves have no surface. Match the
    // actual applied tree, never a neighboring draw's rectangle.
    const window = group.?;
    const tree = window.tree orelse return error.Vulkan;
    if (tree.*.node.x != layer.tree_x or tree.*.node.y != layer.tree_y or
        window.desktop_hidden or !tree.*.node.enabled or @as(?*const anyopaque, tree.*.node.data) != @as(*const anyopaque, @ptrCast(window))) return error.Vulkan;
    var start: ?usize = null;
    var ended = false;
    var chrome = false;
    for (items, 0..) |*item, i| {
        const view: *const c.struct_scene_view = item.view;
        const buffer = view.buffer orelse return error.Vulkan;
        var parent = buffer.*.node.parent;
        while (parent != null and parent != tree) parent = parent.*.node.parent;
        const member = parent == tree;
        if (view.surface) |leaf| {
            if (member != (leaf.*.root == window)) return error.Vulkan;
        }
        if (!member) {
            if (start != null) ended = true;
            continue;
        }
        if (ended or item.head != 0 or view.preview_layer or view.peeked) return error.Vulkan;
        if (view.surface == null and !view.passive) chrome = true;
        if (start == null) start = i;
    }
    if (!chrome) return error.Vulkan;
    return start.?;
}

// Mode 1 never samples tex, but the shared shader statically uses it.
// Keep a valid, independent 1x1 view. Discard undefined contents after
// the preceding fence, so even abandoned recordings need no layout cache.
fn perimeterView(gpu: *Graphics) Fault!c.VkImageView {
    const picture = &gpu.perimeter_dummy;
    try memory.resizeTexture(gpu, picture, 1, 1);
    const barrier: c.VkImageMemoryBarrier = .{
        .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .oldLayout = c.VK_IMAGE_LAYOUT_UNDEFINED,
        .newLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        .dstAccessMask = c.VK_ACCESS_SHADER_READ_BIT,
        .image = picture.handle,
        .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .subresourceRange = memory.color_range,
    };
    imageBarrier(gpu.commands, c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, &barrier);
    return picture.view;
}
const Strip = struct {
    sets: [2]c.VkDescriptorSet,
    count: u32,
    owner: ?usize,
    clip: c.VkRect2D,

    const vertices_at: u64 = @sizeOf(@TypeOf(c.positions));
    const Params = c.struct_ribbon_uniforms;

    fn validate(input: anytype) Fault!void {
        const m = input.mesh;
        if (input.box.width <= 0 or input.box.height <= 0 or
            m.count < 4 or m.count > 256 or m.count % 2 != 0) return error.Vulkan;
        // Validate perimeter geometry before assigning its stack index.
        // A workspace submission already has an owner and cannot use it.
        if (input.owner == null and m.edge == 1) {
            if (!@import("native_perimeter.zig").valid(m)) return error.Vulkan;
            return;
        }
        if (m.edge != 5) return error.Vulkan;
        for (m.vertices[0..m.count]) |v| {
            // Geometry.enclose normalizes x/y; popup_material.geometry
            // reserves w = 12 + v. Reject texture and projection branches.
            if (!(v[0] >= 0 and v[0] <= 1 and v[1] >= 0 and v[1] <= 1 and
                v[2] >= 0 and v[2] <= 1 and v[3] >= 12 and v[3] <= 13)) return error.Vulkan;
        }
    }

    fn prepare(gpu: *Graphics, frame: *const Frame, input: anytype) Fault!Strip {
        const descriptor = if (input.map_id != 0) try perimeterView(gpu) else blk: {
            const slot = &gpu.draws[input.owner orelse 0];
            if (slot.pipeline == null or slot.source == null or slot.texture.view == null) return error.Vulkan;
            break :blk slot.texture.view;
        };
        if (gpu.popup_strip == null) try gpu.buildPipeline(gpu.pass, c.SHADER_RIBBON, 0, true, &gpu.popup_strip);
        const m = input.mesh;
        const box = input.box;
        const width: f32 = @floatFromInt(box.width);
        const height: f32 = @floatFromInt(box.height);
        const params: Params = .{
            .target = .{ @floatFromInt(frame.box.width), @floatFromInt(frame.box.height) },
            .dst = .{ @floatFromInt(@as(i64, box.x) - frame.box.x), @floatFromInt(@as(i64, box.y) - frame.box.y), width, height },
            .mode = @intCast(m.edge),
            .color = m.color,
            .bcolor = m.core_color,
            .fade = m.fade,
            .motion = m.motion,
            .collapse = m.collapse,
            .alpha = 1,
        };
        for (m.vertices[0..m.count], 0..) |v, i| {
            const vertex = [4]f32{ v[0] * width, v[1] * height, v[2], v[3] };
            store(gpu, vertices_at + i * @sizeOf(@TypeOf(vertex)), &vertex);
        }
        // SDR has no encode block. Its aligned slot follows the vertices.
        store(gpu, frame.encode_at, &params);
        const clip = @import("native_damage_rect.zig").local(frame.damage, box);
        var result: Strip = .{
            .count = m.count, .sets = undefined, .owner = input.owner,
            .clip = .{
                .offset = .{ .x = frame.damage.x - frame.box.x + clip.x, .y = frame.damage.y - frame.box.y + clip.y },
                .extent = .{ .width = side(clip.width), .height = side(clip.height) },
            },
        };
        try bindSets(gpu, &result.sets, descriptor, gpu.sampler, frame.encode_at, @sizeOf(Params));
        return result;
    }

    fn record(self: *const Strip, gpu: *Graphics) void {
        // The viewport stays head-local.
        const offset = vertices_at;
        c.vkCmdBindPipeline(gpu.commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, gpu.popup_strip);
        c.vkCmdBindVertexBuffers(gpu.commands, 0, 1, &gpu.staging, &offset);
        c.vkCmdBindDescriptorSets(gpu.commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, gpu.layout, 0, 2, &self.sets, 0, null);
        c.vkCmdDraw(gpu.commands, self.count, 1, 0, 0);
    }
};

// One frame's shape and its place in the staging buffer.
const Frame = struct {
    // The output in the shared layout, and the part of it to draw.
    box: Box,
    damage: Box,
    hdr: bool,
    // Vertices, encode uniforms, one uniform block per draw, uploads, readback.
    encode_at: u64,
    uniforms_at: u64,
    stride: u64,
    readback_at: u64,
    // The next upload.
    offset: u64 = 0,
    // Uniform blocks before the uploads: the draws', then three for each blur.
    blocks: usize = 0,
    smoke: ?Submission = null,

    fn imageFor(self: *const Frame, item: *const c.struct_scene_draw, index: usize) Pixels {
        if (self.smoke) |input| {
            if (input.map_id == 0 and input.owner == index) return input.controls;
        }
        return item.view.*.buffer.*.image;
    }

    fn bindDraw(self: *Frame, gpu: *Graphics, slot: *Slot, item: *const c.struct_scene_draw, uniforms: u64, pixels: Pixels) Fault!void {
        const view: *const c.struct_scene_view = item.view;
        const imported = attachment(pixels);
        if (imported) |texture| {
            if (slot.source != null) slot.drop(gpu.device);
            const image = Imported.from(texture.image).?;
            if (try dma.acquire(gpu, image, texture.wait != null))
                dma.transfer(gpu, image, true, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, c.VK_ACCESS_SHADER_READ_BIT);
        } else try upload(gpu, slot, pixels, &self.offset);
        var params: Shaped = .{
            .target = .{ @floatFromInt(self.box.width), @floatFromInt(self.box.height) },
            .alpha = view.item.content.opacity,
            .dim = @import("native_inactive.zig").uniform(&view.item.content),
            .@"opaque" = if (c.pixman_image_get_format(pixels) == c.PIXMAN_x8r8g8b8) 1 else 0,
        };
        const convert = c.color_uniforms(view, &params.source_color, gpu.hdr_white);
        const shape = item.frame_clip;
        slot.pipeline = try selectPipeline(gpu, convert, frame_clip.sector(shape));
        const inverted = if (imported) |texture| texture.inverted else false;
        const corners = mapping.map(item, inverted) orelse return error.Vulkan;
        params.coords = @bitCast(corners.uv);
        params.dst = corners.dst;
        if (frame_clip.active(shape)) {
            params.use_shape = 1;
            params.origin = .{ @floatFromInt(shape.box.x), @floatFromInt(shape.box.y) };
            params.size = .{ @floatFromInt(shape.box.width), @floatFromInt(shape.box.height) };
            params.radii = @splat(shape.radius);
            if (frame_clip.sector(shape)) {
                params.npoly = -1;
                // Upright composition, as in GLES. Clipping the draw to a
                // head must not change the polar layer's source corners.
                params.sector_map = .{ shape.sector_height, 1 };
                params.border = shape.sector_border;
                params.bcolor = shape.sector_color;
                if (shape.sector_height > 0) {
                    const uv = mapping.sectorCoords(item, inverted) orelse return error.Vulkan;
                    params.sector_coords = @bitCast(uv);
                    params.sector_rect = view.item.content.sector_rect;
                }
                const payload = frame_clip.sectorUniforms(shape);
                for (payload, 0..) |pair, i| params.poly[i] = .{ pair[0], pair[1], 0, 0 };
            }
        }
        const view_handle = if (imported) |texture| Imported.from(texture.image).?.picture.view else slot.texture.view;
        store(gpu, uniforms, &params);
        // Match GLES for resampled clients only when this upload format
        // or imported modifier supports linear sampling. Polar previews
        // already pass their stricter capability gate in drawable().
        const linear = polarLinear(item) or (corners.linear_client and filterable(gpu, pixels));
        const sampler = if (linear) try vulkan.polarSampler(gpu) else gpu.sampler;
        try bindSets(gpu, &slot.sets, view_handle, sampler, uniforms, @sizeOf(Shaped));
    }

    fn bindDraws(self: *Frame, gpu: *Graphics, items: []const c.struct_scene_draw) Fault!void {
        for (items, gpu.draws[0..items.len], 0..) |*item, *slot, i| {
            if (drawable(gpu, item, self.damage)) {
                var local = item.*;
                local.target.x -= self.box.x;
                local.target.y -= self.box.y;
                local.frame_clip = frame_clip.translate(item.frame_clip, self.box.x, self.box.y);
                try self.bindDraw(gpu, slot, &local, self.uniforms_at + i * self.stride, self.imageFor(item, i));
            } else {
                // An insertion can move an unrelated snapshot into this slot.
                if (slot.source != null and slot.source != item.view.*.buffer.*.image) slot.drop(gpu.device);
                slot.pipeline = null;
            }
        }
    }

    // Draws the views, and in between takes each blur from what is below it.
    fn drawScene(self: *Frame, gpu: *Graphics, server: *const c.struct_server, items: []const c.struct_scene_draw, render: *c.VkRenderPassBeginInfo, scene: c.VkImage, strip: ?Strip) Fault!void {
        var from: usize = 0;
        var sets: ?[2]c.VkDescriptorSet = null;
        for (items, 0..) |*item, i| {
            if (item.backdrop.sigma <= 0 or gpu.blur_failed or !c.draw_intersects(item, self.damage)) continue;
            const plan_ = backdrop.Plan.init(server, item, self.box, self.box) orelse continue;
            self.drawViews(gpu, render, from, i, if (sets) |*bound| bound else null, if (strip != null and strip.?.owner != null) strip else null);
            sets = try self.takeBlur(gpu, item, plan_, scene);
            render.renderPass = gpu.blurs[@intFromBool(self.hdr)].resumed;
            from = i;
        }
        self.drawViews(gpu, render, from, items.len, if (sets) |*bound| bound else null, strip);
    }

    fn nextBlock(self: *Frame) u64 {
        defer self.blocks += 1;
        return self.uniforms_at + self.blocks * self.stride;
    }

    // Copies `plan`'s pixels out of the scene, blurs them along rows and then
    // along columns. Returns what draws them back through the view's shape.
    fn takeBlur(self: *Frame, gpu: *Graphics, item: *const c.struct_scene_draw, plan_: backdrop.Plan, scene: c.VkImage) Fault![2]c.VkDescriptorSet {
        const blur = &gpu.blurs[@intFromBool(self.hdr)];
        const commands = gpu.commands;
        const region = plan_.region;
        const valid = plan_.valid;
        const x = valid.x - region.x;
        const y = valid.y - region.y;
        const width: i32 = @intCast(blur.pictures[0].width);
        const height: i32 = @intCast(blur.pictures[0].height);
        var barrier: c.VkImageMemoryBarrier = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dstAccessMask = c.VK_ACCESS_TRANSFER_READ_BIT,
            .oldLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            .image = scene,
            .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
            .subresourceRange = memory.color_range,
        };
        const all = c.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
        // An ordinary frame already ends its pass ready to be copied.
        if (self.hdr) imageBarrier(commands, all, c.VK_PIPELINE_STAGE_TRANSFER_BIT, &barrier);
        barrier.srcAccessMask = 0;
        barrier.dstAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.oldLayout = c.VK_IMAGE_LAYOUT_UNDEFINED;
        barrier.newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.image = blur.pictures[0].handle;
        imageBarrier(commands, all, c.VK_PIPELINE_STAGE_TRANSFER_BIT, &barrier);
        const copy: c.VkImageCopy = .{
            .srcSubresource = memory.color_layers,
            .srcOffset = .{ .x = valid.x, .y = valid.y },
            .dstSubresource = memory.color_layers,
            .dstOffset = .{ .x = x, .y = y },
            .extent = .{ .width = side(valid.width), .height = side(valid.height), .depth = 1 },
        };
        c.vkCmdCopyImage(commands, scene, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, barrier.image, barrier.newLayout, 1, &copy);
        barrier.srcAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = c.VK_ACCESS_SHADER_READ_BIT;
        barrier.oldLayout = barrier.newLayout;
        barrier.newLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        imageBarrier(commands, c.VK_PIPELINE_STAGE_TRANSFER_BIT, c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, &barrier);
        const w = backdrop.number(width);
        const h = backdrop.number(height);
        for (0..2) |i| {
            const params: BlurStep = .{
                .step_uv = if (i == 0) .{ 1 / w, 0 } else .{ 0, 1 / h },
                .src_scale = .{ backdrop.number(region.width) / w, backdrop.number(region.height) / h },
                .sigma = item.backdrop.sigma,
                .limits = plan_.limits(x, y, width, height, i == 1),
            };
            const block = self.nextBlock();
            store(gpu, block, &params);
            var sets: [2]c.VkDescriptorSet = undefined;
            try bindSets(gpu, &sets, blur.pictures[i].view, gpu.sampler, block, @sizeOf(BlurStep));
            const area: c.VkRect2D = .{ .extent = .{ .width = side(region.width), .height = side(region.height) } };
            const clear: c.VkClearValue = .{ .color = .{ .float32 = .{ 0, 0, 0, 1 } } };
            const render: c.VkRenderPassBeginInfo = .{
                .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                .renderPass = blur.step,
                .framebuffer = blur.frames[1 - i],
                .renderArea = area,
                .clearValueCount = 1,
                .pClearValues = &clear,
            };
            const viewport: c.VkViewport = .{ .width = backdrop.number(region.width), .height = backdrop.number(region.height), .maxDepth = 1 };
            const start: u64 = 0;
            c.vkCmdBeginRenderPass(commands, &render, c.VK_SUBPASS_CONTENTS_INLINE);
            c.vkCmdSetViewport(commands, 0, 1, &viewport);
            c.vkCmdSetScissor(commands, 0, 1, &area);
            c.vkCmdBindVertexBuffers(commands, 0, 1, &gpu.staging, &start);
            c.vkCmdBindPipeline(commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, blur.pipeline);
            drawQuad(gpu, &sets);
            c.vkCmdEndRenderPass(commands);
        }
        var box = item.target;
        box.x -= self.box.x;
        box.y -= self.box.y;
        const dst = [4]f32{ backdrop.number(box.x), backdrop.number(box.y), backdrop.number(box.width), backdrop.number(box.height) };
        const params: Shaped = .{
            .target = .{ @floatFromInt(self.box.width), @floatFromInt(self.box.height) },
            .dst = dst,
            .use_shape = 1,
            .origin = dst[0..2].*,
            .size = dst[2..4].*,
            .radii = @splat(frame_clip.radius(item.backdrop.radius, box)),
            .alpha = item.view.*.item.content.opacity,
            .dim = @import("native_inactive.zig").uniform(&item.view.*.item.content),
            .saturation = item.backdrop.saturation,
            .bmap = .{ dst[0] - backdrop.number(region.x), dst[1] - backdrop.number(region.y), 1 / w, 1 / h },
            .mode = 3,
        };
        const block = self.nextBlock();
        store(gpu, block, &params);
        var sets: [2]c.VkDescriptorSet = undefined;
        try bindSets(gpu, &sets, blur.pictures[0].view, gpu.sampler, block, @sizeOf(Shaped));
        return sets;
    }

    // `blurred` is drawn first, below the view that shows it.
    fn drawViews(self: *const Frame, gpu: *Graphics, render: *const c.VkRenderPassBeginInfo, from: usize, to: usize, blurred: ?*const [2]c.VkDescriptorSet, strip: ?Strip) void {
        const commands = gpu.commands;
        c.vkCmdBeginRenderPass(commands, render, c.VK_SUBPASS_CONTENTS_INLINE);
        const viewport: c.VkViewport = .{ .width = @floatFromInt(self.box.width), .height = @floatFromInt(self.box.height), .maxDepth = 1 };
        c.vkCmdSetViewport(commands, 0, 1, &viewport);
        c.vkCmdSetScissor(commands, 0, 1, &render.renderArea);
        const start: u64 = 0;
        c.vkCmdBindVertexBuffers(commands, 0, 1, &gpu.staging, &start);
        var bound: c.VkPipeline = null;
        if (blurred) |sets| {
            bound = if (self.hdr) gpu.linear else gpu.pipeline;
            c.vkCmdBindPipeline(commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, bound);
            drawQuad(gpu, sets);
        }
        for (gpu.draws[from..to], from..) |*slot, i| {
            if (strip) |effect| {
                if (effect.owner == i and effect.clip.extent.width != 0 and effect.clip.extent.height != 0) {
                    c.vkCmdSetScissor(commands, 0, 1, &effect.clip);
                    effect.record(gpu);
                    c.vkCmdSetScissor(commands, 0, 1, &render.renderArea);
                    c.vkCmdBindVertexBuffers(commands, 0, 1, &gpu.staging, &start);
                    bound = null;
                }
            }
            if (slot.pipeline == null) continue;
            if (bound != slot.pipeline) {
                bound = slot.pipeline;
                c.vkCmdBindPipeline(commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, bound);
            }
            drawQuad(gpu, &slot.sets);
        }
        if (strip) |effect| {
            if (effect.owner == null and effect.clip.extent.width != 0 and effect.clip.extent.height != 0) {
                c.vkCmdSetScissor(commands, 0, 1, &effect.clip);
                effect.record(gpu);
            }
        }
        c.vkCmdEndRenderPass(commands);
    }

    // One unit of linear white maps to the configured nits.
    fn encodeHdr(self: *const Frame, gpu: *Graphics, render: *c.VkRenderPassBeginInfo, output: *const Imported) Fault!void {
        var params: Encode = .{
            .target = .{ @floatFromInt(self.box.width), @floatFromInt(self.box.height) },
            .mode = 1,
            .white = gpu.hdr_white / 10000,
        };
        for (0..3) |i| params.adjust[i][i] = 1;
        store(gpu, self.encode_at, &params);
        var sets: [2]c.VkDescriptorSet = undefined;
        try bindSets(gpu, &sets, gpu.fp16.view, gpu.sampler, self.encode_at, @sizeOf(Encode));
        render.renderPass = gpu.hdr_pass;
        render.framebuffer = output.framebuffer;
        c.vkCmdBeginRenderPass(gpu.commands, render, c.VK_SUBPASS_CONTENTS_INLINE);
        c.vkCmdBindPipeline(gpu.commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, gpu.encode);
        drawQuad(gpu, &sets);
        c.vkCmdEndRenderPass(gpu.commands);
    }

    fn copyToOutput(self: *const Frame, gpu: *Graphics, server: *c.struct_server) Fault!void {
        const damage = self.damage;
        const copy: c.VkBufferImageCopy = .{
            .bufferOffset = self.readback_at,
            .imageSubresource = memory.color_layers,
            .imageOffset = .{ .x = damage.x, .y = damage.y },
            .imageExtent = .{ .width = side(damage.width), .height = side(damage.height), .depth = 1 },
        };
        c.vkCmdCopyImageToBuffer(gpu.commands, gpu.target.handle, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, gpu.staging, 1, &copy);
        try finishReadback(gpu, server);
        const pitch: usize = @intCast(@divTrunc(c.pixman_image_get_stride(server.output), 4));
        const width: usize = @intCast(damage.width);
        const dest = c.pixman_image_get_data(server.output) + @as(usize, @intCast(damage.y)) * pitch + @as(usize, @intCast(damage.x));
        const rows = gpu.mapped[@intCast(self.readback_at)..];
        for (0..@intCast(damage.height)) |y| @memcpy(std.mem.sliceAsBytes(dest[y * pitch ..][0..width]), rows[y * width * 4 ..][0 .. width * 4]);
    }
};

fn store(gpu: *Graphics, offset: u64, value: anytype) void {
    const bytes = std.mem.asBytes(value);
    @memcpy(gpu.mapped[@intCast(offset)..][0..bytes.len], bytes);
}

fn drawQuad(gpu: *Graphics, sets: *const [2]c.VkDescriptorSet) void {
    c.vkCmdBindDescriptorSets(gpu.commands, c.VK_PIPELINE_BIND_POINT_GRAPHICS, gpu.layout, 0, sets.len, sets, 0, null);
    c.vkCmdDraw(gpu.commands, 4, 1, 0, 0);
}

fn begin(gpu: *Graphics) Fault!void {
    const info: c.VkCommandBufferBeginInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    try check(gpu.deviceResult(c.vkBeginCommandBuffer(gpu.commands, &info)), "vkBeginCommandBuffer");
}

// Make the copy visible to the host and wait for it.
fn finishReadback(gpu: *Graphics, server: ?*c.struct_server) Fault!void {
    const barrier: c.VkMemoryBarrier = .{
        .sType = c.VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = c.VK_ACCESS_HOST_READ_BIT,
    };
    c.vkCmdPipelineBarrier(gpu.commands, c.VK_PIPELINE_STAGE_TRANSFER_BIT, c.VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0, null, 0, null);
    try check(gpu.deviceResult(c.vkEndCommandBuffer(gpu.commands)), "vkEndCommandBuffer");
    try dma.submit(gpu, server, null);
}

fn drawItems(server: *c.struct_server) []const c.struct_scene_draw {
    const count = server.draws.size / @sizeOf(c.struct_scene_draw);
    if (count == 0) return &.{};
    return @as([*]const c.struct_scene_draw, @ptrCast(@alignCast(server.draws.data)))[0..count];
}

// Lay out the staging buffer for this frame and reserve it.
fn plan(gpu: *Graphics, server: *c.struct_server, items: []const c.struct_scene_draw, output: ?*const Imported, box: Box, smoke: ?Submission) Fault!Frame {
    const strip_bytes = if (smoke) |input| @as(u64, input.mesh.count) * @sizeOf([4]f32) else 0;
    const alignment = gpu.limits.minUniformBufferOffsetAlignment;
    const start = std.mem.alignForward(u64, @sizeOf(@TypeOf(c.positions)) + strip_bytes, alignment);
    const hdr = gpu.hdr_white > 0;
    var frame: Frame = .{
        .box = box,
        .damage = if (output != null) box else backdrop.expand(server, server.damage, null),
        .hdr = hdr,
        .smoke = smoke,
        .encode_at = start,
        .uniforms_at = start + if (hdr) std.mem.alignForward(u64, @sizeOf(Encode), alignment) else if (strip_bytes != 0) std.mem.alignForward(u64, @sizeOf(Strip.Params), alignment) else 0,
        .stride = std.mem.alignForward(u64, @sizeOf(Shaped), alignment),
        .readback_at = undefined,
    };
    frame.blocks = items.len;
    const blurs = countBlurs(gpu, server, items, &frame);
    if (blurs != 0 and hdr) _ = try selectPipeline(gpu, false, false);
    frame.offset = frame.uniforms_at + (items.len + 3 * blurs) * frame.stride;
    var bytes = frame.offset;
    for (items, 0..) |*item, i| {
        // One device allocation per texture plus the target and staging buffer.
        if (i + 2 >= gpu.limits.maxMemoryAllocationCount) return error.Vulkan;
        if (!drawable(gpu, item, frame.damage)) continue;
        const image = frame.imageFor(item, i);
        if (attachment(image) != null or (i < gpu.used and gpu.draws[i].source == image)) continue;
        bytes += @as(u64, side(c.pixman_image_get_width(image))) * side(c.pixman_image_get_height(image)) * 4;
    }
    frame.readback_at = bytes;
    const readback = if (output != null) 0 else @as(u64, side(frame.damage.width)) * side(frame.damage.height) * 4;
    try memory.reserve(gpu, items.len + 1 + 3 * blurs + @as(usize, @intFromBool(strip_bytes != 0)), bytes + readback);
    return frame;
}

// The blurs in this frame, with room made for the largest. Without that room
// the frame shows none, and the surfaces learn it from `gpu_backdrops`.
fn countBlurs(gpu: *Graphics, server: *const c.struct_server, items: []const c.struct_scene_draw, frame: *const Frame) usize {
    if (gpu.blur_failed) return 0;
    var count: usize = 0;
    var width: i32 = 0;
    var height: i32 = 0;
    for (items) |*item| {
        if (item.backdrop.sigma <= 0 or !c.draw_intersects(item, frame.damage)) continue;
        const plan_ = backdrop.Plan.init(server, item, frame.box, frame.box) orelse continue;
        count += 1;
        width = @max(width, plan_.region.width);
        height = @max(height, plan_.region.height);
    }
    if (count == 0) return 0;
    memory.prepareBlur(gpu, frame.hdr, side(width), side(height)) catch {
        gpu.blur_failed = true;
        return 0;
    };
    return count;
}

pub fn compose(gpu: *Graphics, server: *c.struct_server, output: ?*Imported, head: c_uint) Fault!void {
    return composeWithStrip(gpu, server, output, head, null);
}

// Only the actual, fully contained primary panel may supply the extra
// image. The ordinary view always retains its conventional background.
fn workspaceStrip(gpu: *Graphics, server: *c.struct_server, items: []const c.struct_scene_draw, head: c_uint, damage: Box) ?Submission {
    const layer = server.workspace_smoke orelse return null;
    if (gpu.disabled or gpu.blur_failed or gpu.hdr_white != 0 or head != 0 or server.head_count == 0 or
        server.heads[0].hdr_white != 0 or server.locker != null or server.guard_view != null or
        server.capture_suspended or server.desktop_capture_pending != null or server.captures.next != &server.captures) return null;
    const controls = layer.*.controls orelse return null;
    for (items, 0..) |*item, i| {
        if (item.view != layer.*.owner or item.head != head) continue;
        const view: *const c.struct_scene_view = item.view;
        if (view.surface != null or view.passive or view.mask != null or view.item.content.opacity != 1 or
            frame_clip.active(item.frame_clip) or view.buffer == null or view.buffer.*.image == null or
            item.source.x != 0 or item.source.y != 0 or item.source.dest_width != view.box.width or
            item.source.dest_height != view.box.height or !drawable(gpu, item, damage)) return null;
        const width = c.pixman_image_get_width(controls);
        const height = c.pixman_image_get_height(controls);
        if (view.physical_raster) {
            // The quad mapper uses the ordinary image's UVs. Only an
            // uncropped, exact physical twin can replace that image.
            const image = view.buffer.*.image;
            const src = view.item.content.src_box;
            if (width != item.target.width or height != item.target.height or
                width != c.pixman_image_get_width(image) or height != c.pixman_image_get_height(image) or
                src.x != 0 or src.y != 0 or src.width != @as(f64, @floatFromInt(width)) or
                src.height != @as(f64, @floatFromInt(height)) or view.item.content.transform != c.WL_OUTPUT_TRANSFORM_NORMAL or
                view.item.width != view.box.width or view.item.height != view.box.height or
                item.source.width != @as(f64, @floatFromInt(view.box.width)) or
                item.source.height != @as(f64, @floatFromInt(view.box.height))) return null;
        } else if (width != view.box.width or height != view.box.height) return null;
        const input: Submission = .{ .mesh = &layer.*.mesh, .box = item.target, .owner = i, .controls = controls };
        Strip.validate(input) catch return null;
        if (gpu.popup_strip == null) gpu.buildPipeline(gpu.pass, c.SHADER_RIBBON, 0, true, &gpu.popup_strip) catch return null;
        return input;
    }
    return null;
}

fn moveStrip(gpu: *Graphics, server: *c.struct_server, items: []const c.struct_scene_draw, head: c_uint) ?Submission {
    const layer = server.move_perimeter orelse return null;
    const ready = server.move_ready orelse return null;
    if (layer.*.layout != server.capture_layout_revision) return null;
    if (gpu.disabled or gpu.blur_failed or gpu.hdr_white != 0 or head != 0 or server.head_count != 1 or
        server.heads[0].hdr_white != 0 or server.workspace_smoke != null or server.locker != null or
        server.guard_view != null or server.capture_suspended or server.desktop_capture_pending != null or
        server.captures.next != &server.captures or layer.*.mesh.edge != 1 or layer.*.map_id == 0 or !ready(server)) return null;
    var input: Submission = .{ .mesh = &layer.*.mesh, .box = layer.*.box, .map_id = layer.*.map_id };
    Strip.validate(input) catch return null;
    input.owner = moveAnchor(items, input.map_id, layer) catch return null;
    if (gpu.popup_strip == null) gpu.buildPipeline(gpu.pass, c.SHADER_RIBBON, 0, true, &gpu.popup_strip) catch return null;
    return input;
}

pub fn composeWithStrip(gpu: *Graphics, server: *c.struct_server, output: ?*Imported, head: c_uint, replay: ?Submission) Fault!void {
    if (replay) |input| {
        if (gpu.hdr_white != 0 or output != null or input.owner != null) return error.Vulkan;
        try Strip.validate(input);
    }
    try gpu.wait();
    const box = if (output != null) server.heads[head].pixels else c.full_frame(server);
    if (output == null) try memory.resizeTarget(gpu, false, side(box.width), side(box.height));
    const items = drawItems(server);
    if (gpu.hdr_white > 0) try memory.resizeTarget(gpu, true, side(box.width), side(box.height));
    var smoke = replay;
    if (smoke) |*input| {
        if (input.map_id != 0) {
            if (input.mesh.edge != 1 or input.controls != null or server.workspace_smoke != null or
                server.head_count != 1 or head != 0 or server.heads[0].hdr_white != 0 or
                server.locker != null or server.guard_view != null or server.capture_suspended or
                server.desktop_capture_pending != null or server.captures.next != &server.captures) return error.Vulkan;
            input.owner = try moveAnchor(items, input.map_id, null);
        } else if (items.len != 1 or !drawable(gpu, &items[0], server.damage) or
            attachment(items[0].view.*.buffer.*.image) != null) return error.Vulkan;
    } else {
        smoke = workspaceStrip(gpu, server, items, head, if (output != null) box else server.damage);
        if (smoke == null) smoke = moveStrip(gpu, server, items, head);
    }
    var frame = try plan(gpu, server, items, output, box, smoke);
    // The first blur in HDR needs another image to blend in.
    if (gpu.hdr_white > 0 and gpu.fp16.width == 0) try memory.resizeTarget(gpu, true, side(box.width), side(box.height));
    store(gpu, 0, &c.positions);
    try begin(gpu);
    try frame.bindDraws(gpu, items);
    if (frame.offset != frame.readback_at) return error.Vulkan;
    // The CPU output retains pixels outside the render area. The Vulkan
    // target can still start each frame with undefined contents.
    if (output) |target| dma.transfer(gpu, target, true, c.VK_IMAGE_LAYOUT_GENERAL, c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
    const damage = frame.damage;
    const clear: c.VkClearValue = .{ .color = .{ .float32 = .{ 0, 0, 0, 1 } } };
    var render: c.VkRenderPassBeginInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
        .renderPass = if (frame.hdr) gpu.linear_pass else gpu.pass,
        .framebuffer = if (frame.hdr) gpu.linear_frame else if (output) |target| target.framebuffer else gpu.framebuffer,
        .renderArea = .{
            .offset = .{ .x = damage.x - box.x, .y = damage.y - box.y },
            .extent = .{ .width = side(damage.width), .height = side(damage.height) },
        },
        .clearValueCount = 1,
        .pClearValues = &clear,
    };
    const strip = if (smoke) |input| try Strip.prepare(gpu, &frame, input) else null;
    try frame.drawScene(gpu, server, items, &render, if (frame.hdr) gpu.fp16.handle else if (output) |target| target.picture.handle else gpu.target.handle, strip);
    if (frame.hdr) try frame.encodeHdr(gpu, &render, output.?);
    for (gpu.reads[0..gpu.read_count]) |image| dma.transfer(gpu, image, false, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, c.VK_ACCESS_SHADER_READ_BIT);
    const target = output orelse {
        try frame.copyToOutput(gpu, server);
        if (smoke != null and smoke.?.controls != null) server.smoke_submitted = true;
        return;
    };
    dma.transfer(gpu, target, false, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
    try check(gpu.deviceResult(c.vkEndCommandBuffer(gpu.commands)), "vkEndCommandBuffer");
    try dma.submit(gpu, server, target);
    if (smoke != null and smoke.?.controls != null) server.smoke_submitted = true;
}

// Copy an imported client image into its software backing.
pub fn readBack(texture: *const c.struct_texture, pixels: Pixels) Fault!void {
    const image = Imported.from(texture.image).?;
    const gpu = image.gpu;
    const width: usize = image.picture.width;
    const height: usize = image.picture.height;
    try memory.reserve(gpu, 1, width * height * 4);
    _ = try dma.acquire(gpu, image, texture.wait != null);
    try begin(gpu);
    dma.transfer(gpu, image, true, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, c.VK_ACCESS_TRANSFER_READ_BIT);
    const copy: c.VkBufferImageCopy = .{
        .imageSubresource = memory.color_layers,
        .imageExtent = .{ .width = image.picture.width, .height = image.picture.height, .depth = 1 },
    };
    c.vkCmdCopyImageToBuffer(gpu.commands, image.picture.handle, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, gpu.staging, 1, &copy);
    dma.transfer(gpu, image, false, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, c.VK_ACCESS_TRANSFER_READ_BIT);
    try finishReadback(gpu, null);
    const source: [*]align(1) const u32 = @ptrCast(gpu.mapped.ptr);
    const dest = c.pixman_image_get_data(pixels);
    for (0..height) |y| {
        const row = source + (if (texture.inverted) height - 1 - y else y) * width;
        const to = dest[y * width ..][0..width];
        if (image.format == vulkan.pixel_format) @memcpy(to, row) else for (to, row) |*word, rgba| word.* = swapRedBlue(rgba);
    }
}

fn swapRedBlue(word: u32) u32 {
    return word & 0xff00ff00 | (word & 0xff) << 16 | (word >> 16 & 0xff);
}
