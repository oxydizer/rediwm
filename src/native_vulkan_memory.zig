// Images, staging memory and the per-draw slots of the Vulkan renderer.
const std = @import("std");
const c = @import("native_scene");
const vulkan = @import("native_vulkan.zig");
const dma = @import("native_vulkan_dma.zig");
const alloc = std.heap.c_allocator;
const Graphics = vulkan.Graphics;
const Fault = vulkan.Fault;
const check = vulkan.check;

pub const color_range: c.VkImageSubresourceRange = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };
pub const color_layers: c.VkImageSubresourceLayers = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 };

pub const Picture = struct {
    handle: c.VkImage = null,
    memory: c.VkDeviceMemory = null,
    view: c.VkImageView = null,
    width: u32 = 0,
    height: u32 = 0,

    pub fn drop(self: *Picture, device: c.VkDevice) void {
        c.vkDestroyImageView(device, self.view, null);
        c.vkDestroyImage(device, self.handle, null);
        c.vkFreeMemory(device, self.memory, null);
        self.* = .{};
    }

    fn createView(self: *Picture, device: c.VkDevice, pixel: c.VkFormat) Fault!void {
        const info: c.VkImageViewCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = self.handle,
            .viewType = c.VK_IMAGE_VIEW_TYPE_2D,
            .format = pixel,
            .subresourceRange = color_range,
        };
        try check(c.vkCreateImageView(device, &info, null, &self.view), "vkCreateImageView");
    }

    // Leaves the size at zero on failure, so the next frame starts again.
    fn create(self: *Picture, gpu: *Graphics, width: u32, height: u32, pixel: c.VkFormat, usage: c.VkImageUsageFlags) Fault!void {
        const device = gpu.device;
        self.drop(device);
        const info: c.VkImageCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = c.VK_IMAGE_TYPE_2D,
            .format = pixel,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = c.VK_SAMPLE_COUNT_1_BIT,
            .tiling = c.VK_IMAGE_TILING_OPTIMAL,
            .usage = usage,
        };
        try check(c.vkCreateImage(device, &info, null, &self.handle), "vkCreateImage");
        var requirements: c.VkMemoryRequirements = undefined;
        c.vkGetImageMemoryRequirements(device, self.handle, &requirements);
        try allocate(gpu, requirements, c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &self.memory);
        try check(c.vkBindImageMemory(device, self.handle, self.memory, 0), "vkBindImageMemory");
        try self.createView(device, pixel);
        self.width = width;
        self.height = height;
    }

    fn fits(self: *const Picture, gpu: *const Graphics, width: u32, height: u32) Fault!bool {
        if (width == self.width and height == self.height) return true;
        const limit = gpu.limits.maxImageDimension2D;
        if (width == 0 or height == 0 or width > limit or height > limit) return error.Vulkan;
        return false;
    }
};

// A sampled copy of one client image.
pub fn resizeTexture(gpu: *Graphics, texture: *Picture, width: u32, height: u32) Fault!void {
    if (try texture.fits(gpu, width, height)) return;
    try texture.create(gpu, width, height, vulkan.pixel_format, c.VK_IMAGE_USAGE_SAMPLED_BIT | c.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
}

// The private color buffer, or the FP16 image that HDR frames blend in.
pub fn resizeTarget(gpu: *Graphics, linear: bool, width: u32, height: u32) Fault!void {
    const picture = if (linear) &gpu.fp16 else &gpu.target;
    const frame = if (linear) &gpu.linear_frame else &gpu.framebuffer;
    if (try picture.fits(gpu, width, height)) return;
    const limits = &gpu.limits;
    if (width > limits.maxFramebufferWidth or height > limits.maxFramebufferHeight or
        width > limits.maxViewportDimensions[0] or height > limits.maxViewportDimensions[1]) return error.Vulkan;
    c.vkDestroyFramebuffer(gpu.device, frame.*, null);
    frame.* = null;
    var usage: c.VkImageUsageFlags = if (linear)
        c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT
    else
        c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    if (linear and gpu.fp16_copied) usage |= c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    try picture.create(gpu, width, height, if (linear) vulkan.linear_format else vulkan.pixel_format, usage);
    const info: c.VkFramebufferCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = if (linear) gpu.linear_pass else gpu.pass,
        .attachmentCount = 1,
        .pAttachments = &picture.view,
        .width = width,
        .height = height,
        .layers = 1,
    };
    try check(c.vkCreateFramebuffer(gpu.device, &info, null, frame), "vkCreateFramebuffer");
}

/// Makes room for a blur of `width` by `height` in the scene's color format.
/// The caller has waited for the last frame.
pub fn prepareBlur(gpu: *Graphics, linear: bool, width: u32, height: u32) Fault!void {
    const blur = &gpu.blurs[@intFromBool(linear)];
    const format = if (linear) vulkan.linear_format else vulkan.pixel_format;
    if (blur.step == null) try gpu.renderPass(format, true, .blur, &blur.step);
    if (blur.resumed == null) try gpu.renderPass(format, linear, .resumed, &blur.resumed);
    if (blur.pipeline == null) try gpu.buildPipeline(blur.step, c.SHADER_BLUR, 0, false, &blur.pipeline);
    if (linear and !gpu.fp16_copied) {
        // `resizeTarget` makes it again, now with the right to copy.
        gpu.fp16_copied = true;
        gpu.fp16.drop(gpu.device);
    }
    const wide = @max(width, blur.pictures[0].width);
    const high = @max(height, blur.pictures[0].height);
    for (&blur.pictures, &blur.frames) |*picture, *frame| {
        if (try picture.fits(gpu, wide, high)) continue;
        if (wide > gpu.limits.maxFramebufferWidth or high > gpu.limits.maxFramebufferHeight) return error.Vulkan;
        if (frame.* != null) c.vkDestroyFramebuffer(gpu.device, frame.*, null);
        frame.* = null;
        try picture.create(gpu, wide, high, format, c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT | c.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
        const info: c.VkFramebufferCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = blur.step,
            .attachmentCount = 1,
            .pAttachments = &picture.view,
            .width = wide,
            .height = high,
            .layers = 1,
        };
        try check(c.vkCreateFramebuffer(gpu.device, &info, null, frame), "vkCreateFramebuffer");
    }
}

fn allocate(gpu: *Graphics, requirements: c.VkMemoryRequirements, flags: c.VkMemoryPropertyFlags, allocation: *c.VkDeviceMemory) Fault!void {
    for (gpu.memory.memoryTypes[0..gpu.memory.memoryTypeCount], 0..) |kind, i| {
        if (requirements.memoryTypeBits & @as(u32, 1) << @intCast(i) == 0 or kind.propertyFlags & flags != flags) continue;
        const info: c.VkMemoryAllocateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = requirements.size,
            .memoryTypeIndex = @intCast(i),
        };
        return check(c.vkAllocateMemory(gpu.device, &info, null, allocation), "vkAllocateMemory");
    }
    return error.Vulkan;
}

pub fn dropStaging(gpu: *Graphics) void {
    if (gpu.mapped.len != 0) c.vkUnmapMemory(gpu.device, gpu.allocation);
    c.vkDestroyBuffer(gpu.device, gpu.staging, null);
    c.vkFreeMemory(gpu.device, gpu.allocation, null);
    gpu.mapped = &.{};
    gpu.allocation = null;
    gpu.staging = null;
}

fn createStaging(gpu: *Graphics, bytes: u64) Fault!void {
    const device = gpu.device;
    dropStaging(gpu);
    const info: c.VkBufferCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = bytes,
        .usage = c.VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | c.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
            c.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | c.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
    };
    try check(c.vkCreateBuffer(device, &info, null, &gpu.staging), "vkCreateBuffer");
    var requirements: c.VkMemoryRequirements = undefined;
    c.vkGetBufferMemoryRequirements(device, gpu.staging, &requirements);
    try allocate(gpu, requirements, c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, &gpu.allocation);
    try check(c.vkBindBufferMemory(device, gpu.staging, gpu.allocation, 0), "vkBindBufferMemory");
    var mapped: ?*anyopaque = null;
    try check(c.vkMapMemory(device, gpu.allocation, 0, bytes, 0, &mapped), "vkMapMemory");
    gpu.mapped = @as([*]u8, @ptrCast(mapped.?))[0..@intCast(bytes)];
}

// What one scene draw needs. The texture is reused while its source stays.
pub const Slot = struct {
    texture: Picture = .{},
    pipeline: c.VkPipeline = null,
    source: ?*c.pixman_image_t = null,
    sets: [2]c.VkDescriptorSet = @splat(null),

    pub fn drop(self: *Slot, device: c.VkDevice) void {
        self.texture.drop(device);
        if (self.source) |source| _ = c.pixman_image_unref(source);
        self.source = null;
    }
};

fn growSlots(gpu: *Graphics, count: usize) Fault!void {
    const old = gpu.draws.len;
    gpu.draws = alloc.realloc(gpu.draws, count) catch return error.Vulkan;
    @memset(gpu.draws[old..], .{});
    alloc.free(gpu.waits);
    alloc.free(gpu.stages);
    alloc.free(gpu.reads);
    gpu.waits = &.{};
    gpu.stages = &.{};
    gpu.reads = &.{};
    // Every draw can wait for its client. The output adds one more.
    gpu.waits = alloc.alloc(c.VkSemaphore, count + 1) catch return error.Vulkan;
    gpu.stages = alloc.alloc(c.VkPipelineStageFlags, count + 1) catch return error.Vulkan;
    gpu.reads = alloc.alloc(*dma.Imported, count) catch return error.Vulkan;
    c.vkDestroyDescriptorPool(gpu.device, gpu.descriptors, null);
    gpu.descriptors = null;
    const total: u32 = @intCast(count);
    const sizes = [_]c.VkDescriptorPoolSize{
        .{ .type = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = total * 2 },
        .{ .type = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = total },
    };
    const info: c.VkDescriptorPoolCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = total * 2,
        .poolSizeCount = sizes.len,
        .pPoolSizes = &sizes,
    };
    try check(c.vkCreateDescriptorPool(gpu.device, &info, null, &gpu.descriptors), "vkCreateDescriptorPool");
}

// The completion fence guards reuse of the command pool and staging
// allocation. A direct frame can remain in flight during event dispatch.
pub fn reserve(gpu: *Graphics, count: usize, bytes: u64) Fault!void {
    const device = gpu.device;
    try gpu.wait();
    dma.clearWaits(gpu);
    try check(gpu.deviceResult(c.vkResetCommandPool(device, gpu.pool, 0)), "vkResetCommandPool");
    if (gpu.descriptors != null) try check(gpu.deviceResult(c.vkResetDescriptorPool(device, gpu.descriptors, 0)), "vkResetDescriptorPool");
    if (count > gpu.draws.len) try growSlots(gpu, count);
    if (gpu.reads.len < count) return error.Vulkan;
    if (count < gpu.used) for (gpu.draws[count..gpu.used]) |*slot| slot.drop(device);
    gpu.used = count;
    if (bytes > gpu.mapped.len) try createStaging(gpu, bytes);
}
