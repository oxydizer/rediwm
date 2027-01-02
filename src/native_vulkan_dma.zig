// Vulkan external memory and sync-file ownership for native RGB buffers.
const std = @import("std");
const c = @import("native_scene");
const vulkan = @import("native_vulkan.zig");
const memory = @import("native_vulkan_memory.zig");
const dmabuf_sync = @import("platform").dmabuf_sync;
const alloc = std.heap.c_allocator;
const Graphics = vulkan.Graphics;
const Fault = vulkan.Fault;
const Layout = c.struct_dma_layout;
const planes_max = c.DMA_PLANES;

const extensions = [_][*:0]const u8{
    c.VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,        c.VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
    c.VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME, c.VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
    c.VK_EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME,       c.VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
    c.VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME,
};

// A DMA-BUF as a sampled client image or as a render target.
pub const Imported = struct {
    gpu: *Graphics,
    picture: memory.Picture = .{},
    framebuffer: c.VkFramebuffer = null,
    format: c.VkFormat,
    linear_filter: bool = false,
    // Its implicit fences are exchanged through this descriptor.
    fd: c_int,

    pub fn from(image: ?*c.struct_gpu_image) ?*Imported {
        return @ptrCast(@alignCast(image));
    }

    fn destroy(self: *Imported) void {
        const device = self.gpu.device;
        self.gpu.wait() catch {};
        c.vkDestroyFramebuffer(device, self.framebuffer, null);
        self.picture.drop(device);
        _ = std.c.close(self.fd);
        alloc.destroy(self);
    }

    fn create(self: *Imported, dma: *const Layout, target: bool) Fault!void {
        const device = self.gpu.device;
        const layouts = planeLayouts(dma);
        const modifier: c.VkImageDrmFormatModifierExplicitCreateInfoEXT = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
            .drmFormatModifier = dma.modifier,
            .drmFormatModifierPlaneCount = dma.planes,
            .pPlaneLayouts = &layouts,
        };
        const external: c.VkExternalMemoryImageCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
            .pNext = &modifier,
            .handleTypes = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
        };
        const info: c.VkImageCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .pNext = &external,
            .imageType = c.VK_IMAGE_TYPE_2D,
            .format = self.format,
            .extent = .{ .width = @bitCast(dma.width), .height = @bitCast(dma.height), .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = c.VK_SAMPLE_COUNT_1_BIT,
            .usage = usage(target),
            .tiling = c.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
        };
        if (c.vkCreateImage(device, &info, null, &self.picture.handle) != c.VK_SUCCESS) return error.Vulkan;
        try self.bindMemory();
        const view: c.VkImageViewCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = self.picture.handle,
            .viewType = c.VK_IMAGE_VIEW_TYPE_2D,
            .format = self.format,
            .subresourceRange = memory.color_range,
        };
        if (c.vkCreateImageView(device, &view, null, &self.picture.view) != c.VK_SUCCESS) return error.Vulkan;
        self.picture.width = @bitCast(dma.width);
        self.picture.height = @bitCast(dma.height);
        if (target) try self.createFramebuffer(dma.format == c.DRM_FORMAT_XRGB2101010);
    }

    fn createFramebuffer(self: *Imported, hdr: bool) Fault!void {
        const gpu = self.gpu;
        if (hdr) try gpu.initHdr();
        const info: c.VkFramebufferCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = if (hdr) gpu.hdr_pass else gpu.pass,
            .attachmentCount = 1,
            .pAttachments = &self.picture.view,
            .width = self.picture.width,
            .height = self.picture.height,
            .layers = 1,
        };
        if (c.vkCreateFramebuffer(gpu.device, &info, null, &self.framebuffer) != c.VK_SUCCESS) return error.Vulkan;
    }

    fn bindMemory(self: *Imported) Fault!void {
        const gpu = self.gpu;
        var requirements: c.VkMemoryRequirements = undefined;
        c.vkGetImageMemoryRequirements(gpu.device, self.picture.handle, &requirements);
        var props: c.VkMemoryFdPropertiesKHR = .{ .sType = c.VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
        if (gpu.fd_properties.?(gpu.device, c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, self.fd, &props) != c.VK_SUCCESS) return error.Vulkan;
        const kinds = props.memoryTypeBits & requirements.memoryTypeBits;
        if (kinds == 0) return error.Vulkan;
        const dedicated: c.VkMemoryDedicatedAllocateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .image = self.picture.handle,
        };
        const imported: c.VkImportMemoryFdInfoKHR = .{
            .sType = c.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
            .pNext = &dedicated,
            .handleType = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            .fd = duplicate(self.fd) orelse return error.Vulkan,
        };
        const info: c.VkMemoryAllocateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = &imported,
            .allocationSize = requirements.size,
            .memoryTypeIndex = @ctz(kinds),
        };
        // A successful allocation owns the descriptor.
        if (c.vkAllocateMemory(gpu.device, &info, null, &self.picture.memory) != c.VK_SUCCESS) {
            _ = std.c.close(imported.fd);
            return error.Vulkan;
        }
        if (c.vkBindImageMemory(gpu.device, self.picture.handle, self.picture.memory, 0) != c.VK_SUCCESS) return error.Vulkan;
    }
};

fn duplicate(fd: c_int) ?c_int {
    const copy = c.fcntl(fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
    return if (copy < 0) null else copy;
}

fn planeLayouts(dma: *const Layout) [planes_max]c.VkSubresourceLayout {
    var layouts: [planes_max]c.VkSubresourceLayout = @splat(.{});
    for (layouts[0..dma.planes], dma.offset[0..dma.planes], dma.stride[0..dma.planes]) |*layout, offset, stride| {
        layout.offset = offset;
        layout.rowPitch = stride;
    }
    return layouts;
}

fn hasExtensions(physical: c.VkPhysicalDevice, required: []const [*:0]const u8) bool {
    var count: u32 = 0;
    if (c.vkEnumerateDeviceExtensionProperties(physical, null, &count, null) != c.VK_SUCCESS) return false;
    const available = alloc.alloc(c.VkExtensionProperties, count) catch return false;
    defer alloc.free(available);
    if (c.vkEnumerateDeviceExtensionProperties(physical, null, &count, available.ptr) != c.VK_SUCCESS) return false;
    for (required) |wanted| {
        for (available[0..count]) |*extension| {
            if (std.mem.orderZ(u8, wanted, @ptrCast(&extension.extensionName)) == .eq) break;
        } else return false;
    }
    return true;
}

pub fn drmPair(physical: c.VkPhysicalDevice) ?@import("native_vulkan_match.zig").Pair {
    if (!hasExtensions(physical, &.{c.VK_EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME})) return null;
    var drm: c.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
    var properties: c.VkPhysicalDeviceProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
    c.vkGetPhysicalDeviceProperties2(physical, &properties);
    return @import("native_vulkan_match.zig").Pair.fromProperties(drm);
}

// Whether this device can exchange DMA-BUFs and sync files. The extensions
// are then added to the device info.
pub fn configure(gpu: *Graphics, physical: c.VkPhysicalDevice, info: *c.VkDeviceCreateInfo) bool {
    if (!hasExtensions(physical, &extensions)) return false;
    var drm: c.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
    var properties: c.VkPhysicalDeviceProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
    c.vkGetPhysicalDeviceProperties2(physical, &properties);
    if (drm.hasRender == 0) return false;
    const path = std.fmt.bufPrintSentinel(&gpu.node, "/dev/dri/renderD{d}", .{drm.renderMinor}, 0) catch return false;
    var node: c.struct_stat = undefined;
    if (c.stat(path, &node) != 0 or node.st_mode & c.S_IFMT != c.S_IFCHR) return false;
    if (gpu.bound) |bound| {
        if (node.st_rdev != bound.render_dev or drm.hasPrimary == 0 or drm.primaryMajor != bound.primary_major or
            drm.primaryMinor != bound.primary_minor or drm.renderMajor != bound.render_major or drm.renderMinor != bound.render_minor) return false;
    }
    const query: c.VkPhysicalDeviceExternalSemaphoreInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO,
        .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
    };
    var caps: c.VkExternalSemaphoreProperties = .{ .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES };
    c.vkGetPhysicalDeviceExternalSemaphoreProperties(physical, &query, &caps);
    const both = c.VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT | c.VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT;
    if (caps.externalSemaphoreFeatures & both != both) return false;
    info.enabledExtensionCount = extensions.len;
    info.ppEnabledExtensionNames = @ptrCast(&extensions);
    return true;
}

pub fn init(gpu: *Graphics) bool {
    const device = gpu.device;
    gpu.fd_properties = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetMemoryFdPropertiesKHR"));
    gpu.export_fence = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetSemaphoreFdKHR"));
    gpu.import_fence = @ptrCast(c.vkGetDeviceProcAddr(device, "vkImportSemaphoreFdKHR"));
    if (gpu.fd_properties == null or gpu.export_fence == null or gpu.import_fence == null) return false;
    const external: c.VkExportSemaphoreCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,
        .handleTypes = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
    };
    const info: c.VkSemaphoreCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &external };
    return c.vkCreateSemaphore(device, &info, null, &gpu.ready) == c.VK_SUCCESS;
}

fn usage(target: bool) c.VkImageUsageFlags {
    return if (target)
        c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT | c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
    else
        c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT;
}

fn importable(gpu: *Graphics, format: c.VkFormat, modifier: u64, target: bool, width: u32, height: u32) bool {
    const layout: c.VkPhysicalDeviceImageDrmFormatModifierInfoEXT = .{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
        .drmFormatModifier = modifier,
        .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE,
    };
    const external: c.VkPhysicalDeviceExternalImageFormatInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
        .pNext = &layout,
        .handleType = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
    };
    const info: c.VkPhysicalDeviceImageFormatInfo2 = .{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        .pNext = &external,
        .format = format,
        .type = c.VK_IMAGE_TYPE_2D,
        .tiling = c.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
        .usage = usage(target),
    };
    var shared: c.VkExternalImageFormatProperties = .{ .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
    var props: c.VkImageFormatProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &shared };
    if (c.vkGetPhysicalDeviceImageFormatProperties2(gpu.physical, &info, &props) != c.VK_SUCCESS) return false;
    const limit = props.imageFormatProperties.maxExtent;
    return shared.externalMemoryProperties.externalMemoryFeatures & c.VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT != 0 and
        width <= limit.width and height <= limit.height;
}

// The caller frees the list, which the shared header allocates with calloc.
fn modifiers(gpu: *Graphics, format: c.VkFormat) ?[]c.VkDrmFormatModifierPropertiesEXT {
    var list: c.VkDrmFormatModifierPropertiesListEXT = undefined;
    if (!c.attachment_modifiers(gpu.physical, format, &list)) return null;
    return list.pDrmFormatModifierProperties[0..list.drmFormatModifierCount];
}

export fn gpu_enumerate(graphics: ?*c.struct_graphics, formats: ?*c.struct_dma_formats) ?[*:0]const u8 {
    const gpu = Graphics.from(graphics).?;
    for ([_]u32{ c.DRM_FORMAT_XRGB8888, c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XBGR8888, c.DRM_FORMAT_ABGR8888 }) |rgb| {
        const format = c.drm_format(rgb);
        const list = modifiers(gpu, format) orelse continue;
        defer c.free(list.ptr);
        for (list) |entry| {
            if (entry.drmFormatModifierPlaneCount > planes_max or !importable(gpu, format, entry.drmFormatModifier, false, 1, 1)) continue;
            if (!c.dma_offer(formats, rgb, entry.drmFormatModifier)) return null;
        }
    }
    return &gpu.node;
}

fn planeCount(gpu: *Graphics, format: c.VkFormat, modifier: u64, linear: *bool) u32 {
    const list = modifiers(gpu, format) orelse return 0;
    defer c.free(list.ptr);
    var planes: u32 = 0;
    for (list) |entry| {
        if (entry.drmFormatModifier == modifier) {
            planes = entry.drmFormatModifierPlaneCount;
            linear.* = entry.drmFormatModifierTilingFeatures & c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT != 0;
        }
    }
    return planes;
}

export fn gpu_drop(image: ?*c.struct_gpu_image) void {
    if (Imported.from(image)) |imported| imported.destroy();
}

export fn gpu_import(graphics: ?*c.struct_graphics, dma: *const Layout, target: bool) ?*c.struct_gpu_image {
    const gpu = Graphics.from(graphics).?;
    const format = c.drm_format(dma.format);
    if (!gpu.interop or format == c.VK_FORMAT_UNDEFINED or dma.modifier == c.NATIVE_MOD_INVALID or
        !importable(gpu, format, dma.modifier, target, @bitCast(dma.width), @bitCast(dma.height))) return null;
    var linear = false;
    const planes = planeCount(gpu, format, dma.modifier, &linear);
    if (planes == 0 or planes != dma.planes or planes > planes_max) return null;
    if (!c.vk_shared_backing(dma.modifier, @intCast(planes), &dma.fd)) return null;
    const fd = duplicate(dma.fd[0]) orelse return null;
    const image = alloc.create(Imported) catch {
        _ = std.c.close(fd);
        return null;
    };
    image.* = .{ .gpu = gpu, .format = format, .fd = fd, .linear_filter = linear };
    image.create(dma, target) catch {
        image.destroy();
        return null;
    };
    return @ptrCast(image);
}

// Take an image from its foreign owner for this frame, or give it back.
pub fn transfer(gpu: *Graphics, image: *const Imported, take: bool, layout: c.VkImageLayout, access: c.VkAccessFlags) void {
    const foreign: u32 = c.VK_QUEUE_FAMILY_FOREIGN_EXT;
    const barrier: c.VkImageMemoryBarrier = .{
        .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = if (take) 0 else access,
        .dstAccessMask = if (take) access else 0,
        .oldLayout = if (take) c.VK_IMAGE_LAYOUT_GENERAL else layout,
        .newLayout = if (take) layout else c.VK_IMAGE_LAYOUT_GENERAL,
        .srcQueueFamilyIndex = if (take) foreign else gpu.family,
        .dstQueueFamilyIndex = if (take) gpu.family else foreign,
        .image = image.picture.handle,
        .subresourceRange = memory.color_range,
    };
    const all = c.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    c.vkCmdPipelineBarrier(gpu.commands, all, all, 0, 0, null, 0, null, 1, &barrier);
}

pub fn clearWaits(gpu: *Graphics) void {
    while (gpu.waiting != 0) {
        gpu.waiting -= 1;
        c.vkDestroySemaphore(gpu.device, gpu.waits[gpu.waiting], null);
    }
    gpu.read_count = 0;
}

fn importWait(gpu: *Graphics, image: *const Imported, write: bool) Fault!void {
    const fd = dmabuf_sync.exportFence(image.fd, write) orelse return error.Vulkan;
    // A successful import owns the descriptor.
    errdefer _ = std.c.close(fd);
    const create: c.VkSemaphoreCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
    var wait: c.VkSemaphore = undefined;
    if (c.vkCreateSemaphore(gpu.device, &create, null, &wait) != c.VK_SUCCESS) return error.Vulkan;
    const info: c.VkImportSemaphoreFdInfoKHR = .{
        .sType = c.VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,
        .semaphore = wait,
        .flags = c.VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,
        .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
        .fd = fd,
    };
    if (gpu.deviceResult(gpu.import_fence.?(gpu.device, &info)) != c.VK_SUCCESS) {
        c.vkDestroySemaphore(gpu.device, wait, null);
        return error.Vulkan;
    }
    gpu.stages[gpu.waiting] = c.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    gpu.waits[gpu.waiting] = wait;
    gpu.waiting += 1;
}

// Returns true the first time a frame reads the image.
pub fn acquire(gpu: *Graphics, image: *Imported, explicit_sync: bool) Fault!bool {
    if (std.mem.findScalar(*Imported, gpu.reads[0..gpu.read_count], image) != null) return false;
    if (!explicit_sync) try importWait(gpu, image, false);
    gpu.reads[gpu.read_count] = image;
    gpu.read_count += 1;
    return true;
}

// A direct frame publishes its completion fence on the target. Every other
// frame is read by the CPU, so wait for it here.
pub fn submit(gpu: *Graphics, server: ?*c.struct_server, output: ?*const Imported) Fault!void {
    if (output) |target| try importWait(gpu, target, true);
    const info: c.VkSubmitInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .waitSemaphoreCount = gpu.waiting,
        .pWaitSemaphores = gpu.waits.ptr,
        .pWaitDstStageMask = gpu.stages.ptr,
        .commandBufferCount = 1,
        .pCommandBuffers = &gpu.commands,
        .signalSemaphoreCount = @intFromBool(output != null),
        .pSignalSemaphores = &gpu.ready,
    };
    {
        const watching = gpu.beginWait();
        defer Graphics.endWait(watching);
        if (gpu.deviceResult(c.vkResetFences(gpu.device, 1, &gpu.completion)) != c.VK_SUCCESS or
            gpu.deviceResult(c.vkQueueSubmit(gpu.queue, 1, &info, gpu.completion)) != c.VK_SUCCESS) return error.Vulkan;
    }
    gpu.pending = true;
    const target = output orelse return gpu.wait();
    const request: c.VkSemaphoreGetFdInfoKHR = .{
        .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,
        .semaphore = gpu.ready,
        .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
    };
    var fence: c_int = undefined;
    if (gpu.export_fence.?(gpu.device, &request, &fence) != c.VK_SUCCESS) {
        gpu.wait() catch {};
        gpu.disabled = true;
        gpu.reportFailure();
        return error.Vulkan;
    }
    if (!c.dma_publish(server, target.fd, fence)) try gpu.wait();
}
