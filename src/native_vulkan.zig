// Native Vulkan shares the scene pass SPIR-V. Imported images are borrowed
// only while recording a frame and retained by the completion fence.
const std = @import("std");
const c = @import("native_scene");
const dma = @import("native_vulkan_dma.zig");
const memory = @import("native_vulkan_memory.zig");
const drawing = @import("native_vulkan_draw.zig");
const alloc = std.heap.c_allocator;
const Server = c.struct_server;

pub const pixel_format: c.VkFormat = c.VK_FORMAT_B8G8R8A8_UNORM;
pub const linear_format: c.VkFormat = c.VK_FORMAT_R16G16B16A16_SFLOAT;
pub const Fault = error{Vulkan};

pub fn check(result: c.VkResult, operation: [*:0]const u8) Fault!void {
    if (result == c.VK_SUCCESS) return;
    std.debug.print("native Vulkan: {s} failed ({d})\n", .{ operation, result });
    return error.Vulkan;
}

pub const Graphics = struct {
    instance: c.VkInstance = null,
    physical: c.VkPhysicalDevice = null,
    device: c.VkDevice = null,
    family: u32 = 0,
    queue: c.VkQueue = null,
    limits: c.VkPhysicalDeviceLimits = undefined,
    memory: c.VkPhysicalDeviceMemoryProperties = undefined,
    // One frame is in flight at most. The fence guards everything it uses.
    completion: c.VkFence = null,
    pending: bool = false,
    supervised: ?*Server = null,
    loss_reported: bool = false,
    disabled: bool = false,
    pool: c.VkCommandPool = null,
    commands: c.VkCommandBuffer = null,
    // DMA-BUF exchange.
    interop: bool = false,
    node: [128:0]u8 = @splat(0),
    bound: ?c.struct_native_vulkan_nodes = null,
    formats: ?*c.struct_dma_formats = null,
    fd_properties: c.PFN_vkGetMemoryFdPropertiesKHR = null,
    export_fence: c.PFN_vkGetSemaphoreFdKHR = null,
    import_fence: c.PFN_vkImportSemaphoreFdKHR = null,
    ready: c.VkSemaphore = null,
    waits: []c.VkSemaphore = &.{},
    stages: []c.VkPipelineStageFlags = &.{},
    waiting: u32 = 0,
    reads: []*dma.Imported = &.{},
    read_count: u32 = 0,
    // Pipelines. HDR frames blend in a linear FP16 image first.
    sets: [2]c.VkDescriptorSetLayout = @splat(null),
    layout: c.VkPipelineLayout = null,
    sampler: c.VkSampler = null,
    polar_sampler: c.VkSampler = null,
    upload_linear: bool = false,
    descriptors: c.VkDescriptorPool = null,
    pass: c.VkRenderPass = null,
    linear_pass: c.VkRenderPass = null,
    hdr_pass: c.VkRenderPass = null,
    pipeline: c.VkPipeline = null,
    popup_strip: c.VkPipeline = null,
    perimeter_dummy: memory.Picture = .{},
    converted: c.VkPipeline = null,
    linear: c.VkPipeline = null,
    linear_color: c.VkPipeline = null,
    sectors: [4]c.VkPipeline = @splat(null),
    encode: c.VkPipeline = null,
    hdr_white: f32 = 0,
    // What a blur needs, made for the first one of each color format.
    blurs: [2]Blur = @splat(.{}),
    blur_failed: bool = false,
    // Images and staging memory.
    target: memory.Picture = .{},
    framebuffer: c.VkFramebuffer = null,
    fp16: memory.Picture = .{},
    // The FP16 image can be copied from, for a blur.
    fp16_copied: bool = false,
    linear_frame: c.VkFramebuffer = null,
    staging: c.VkBuffer = null,
    allocation: c.VkDeviceMemory = null,
    mapped: []u8 = &.{},
    draws: []memory.Slot = &.{},
    used: usize = 0,

    pub fn from(graphics: ?*c.struct_graphics) ?*Graphics {
        return @ptrCast(@alignCast(graphics));
    }

    // The server outlives the renderer. No watchdog for an idle pending
    // buffer, a released seat, or normal shutdown (publish is cleared first).
    fn liveHost(self: *Graphics) ?*const c.struct_desktop_host {
        const server = self.supervised orelse return null;
        if (self.loss_reported or server.publish == null or server.retiring_clients or server.capture_suspended) return null;
        return server.desktop_input;
    }

    pub fn reportFailure(self: *Graphics) void {
        const host = self.liveHost() orelse return;
        const report = host.gpu_started orelse return;
        self.loss_reported = true;
        report(host.context, false);
    }

    pub fn deviceResult(self: *Graphics, result: c.VkResult) c.VkResult {
        if (result == c.VK_ERROR_DEVICE_LOST) self.reportFailure();
        return result;
    }

    pub fn beginWait(self: *Graphics) ?*const c.struct_desktop_host {
        const host = self.liveHost() orelse return null;
        const notify = host.gpu_wait orelse return null;
        notify(host.context, true);
        return host;
    }

    pub fn endWait(watching: ?*const c.struct_desktop_host) void {
        if (watching) |host| host.gpu_wait.?(host.context, false);
    }

    // A direct frame can remain in flight during event dispatch.
    pub fn wait(self: *Graphics) Fault!void {
        if (!self.pending) return;
        const watching = self.beginWait();
        defer endWait(watching);
        if (self.deviceResult(c.vkWaitForFences(self.device, 1, &self.completion, c.VK_TRUE, std.math.maxInt(u64))) != c.VK_SUCCESS) return error.Vulkan;
        self.pending = false;
    }

    pub fn buildPipeline(self: *Graphics, pass: c.VkRenderPass, family: c.enum_shader_family, flags: c_uint, blend: bool, pipeline: *c.VkPipeline) Fault!void {
        var operation: [*c]const u8 = undefined;
        const result = c.scene_build_pipeline(self.device, null, pass, self.layout, family, flags, blend, pipeline, &operation);
        try check(result, operation);
    }

    pub fn initHdr(self: *Graphics) Fault!void {
        if (self.encode != null) return;
        var properties: c.VkFormatProperties = undefined;
        c.vkGetPhysicalDeviceFormatProperties(self.physical, linear_format, &properties);
        const required = c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | c.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
            c.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;
        if (properties.optimalTilingFeatures & required != required) return error.Vulkan;
        if (self.linear_pass == null) try self.renderPass(linear_format, true, .start, &self.linear_pass);
        if (self.hdr_pass == null) try self.renderPass(c.VK_FORMAT_A2R10G10B10_UNORM_PACK32, false, .start, &self.hdr_pass);
        try self.buildPipeline(self.hdr_pass, c.SHADER_ENCODE, 0, false, &self.encode);
    }

    /// A frame starts over a cleared image and resumes after a blur took a
    /// copy of it. A blur step replaces a picture that was just read.
    pub const Use = enum { start, resumed, blur };

    // `sampled`: a shader reads the result, not a copy.
    pub fn renderPass(self: *Graphics, pixel: c.VkFormat, sampled: bool, use: Use, pass: *c.VkRenderPass) Fault!void {
        const attachment: c.VkAttachmentDescription = .{
            .format = pixel,
            .samples = c.VK_SAMPLE_COUNT_1_BIT,
            .loadOp = if (use == .resumed) c.VK_ATTACHMENT_LOAD_OP_LOAD else c.VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = c.VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = c.VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = c.VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = if (use == .resumed) c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL else c.VK_IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = if (sampled) c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        };
        const color: c.VkAttachmentReference = .{ .attachment = 0, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        const subpass: c.VkSubpassDescription = .{
            .pipelineBindPoint = c.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = 1,
            .pColorAttachments = &color,
        };
        var dependencies: [2]c.VkSubpassDependency = undefined;
        dependencies[0] = .{
            .srcSubpass = 0,
            .dstSubpass = c.VK_SUBPASS_EXTERNAL,
            .srcStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstStageMask = if (sampled) c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT else c.VK_PIPELINE_STAGE_TRANSFER_BIT,
            .srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dstAccessMask = if (sampled) c.VK_ACCESS_SHADER_READ_BIT else c.VK_ACCESS_TRANSFER_READ_BIT,
        };
        // Only a pass that follows other work on its image waits for it.
        dependencies[1] = .{
            .srcSubpass = c.VK_SUBPASS_EXTERNAL,
            .dstSubpass = 0,
            .srcStageMask = c.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
            .dstStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .srcAccessMask = c.VK_ACCESS_MEMORY_WRITE_BIT,
            .dstAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        };
        const info: c.VkRenderPassCreateInfo = .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 1,
            .pAttachments = &attachment,
            .subpassCount = 1,
            .pSubpasses = &subpass,
            .dependencyCount = if (use == .start) 1 else 2,
            .pDependencies = &dependencies,
        };
        try check(c.vkCreateRenderPass(self.device, &info, null, pass), "vkCreateRenderPass");
    }
};

/// Two pictures that a blur goes through, and the passes around it.
pub const Blur = struct {
    pictures: [2]memory.Picture = @splat(.{}),
    frames: [2]c.VkFramebuffer = @splat(null),
    step: c.VkRenderPass = null,
    resumed: c.VkRenderPass = null,
    pipeline: c.VkPipeline = null,

    fn drop(self: *Blur, device: c.VkDevice) void {
        for (self.frames) |frame| if (frame != null) c.vkDestroyFramebuffer(device, frame, null);
        for (&self.pictures) |*picture| if (picture.handle != null) picture.drop(device);
        if (self.pipeline != null) c.vkDestroyPipeline(device, self.pipeline, null);
        for ([_]c.VkRenderPass{ self.step, self.resumed }) |pass| if (pass != null) c.vkDestroyRenderPass(device, pass, null);
    }
};

fn graphicsFamily(physical: c.VkPhysicalDevice) ?u32 {
    var count: u32 = 0;
    c.vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, null);
    const families = alloc.alloc(c.VkQueueFamilyProperties, count) catch return null;
    defer alloc.free(families);
    c.vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, families.ptr);
    for (families[0..count], 0..) |family, i| {
        if (family.queueFlags & c.VK_QUEUE_GRAPHICS_BIT != 0) return @intCast(i);
    }
    return null;
}

fn selectDevice(gpu: *Graphics, physical: c.VkPhysicalDevice) Fault!void {
    var props: c.VkPhysicalDeviceProperties = undefined;
    c.vkGetPhysicalDeviceProperties(physical, &props);
    if (props.apiVersion < c.VK_API_VERSION_1_1) return error.Vulkan;
    var features: c.VkFormatProperties = undefined;
    c.vkGetPhysicalDeviceFormatProperties(physical, pixel_format, &features);
    const required = c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | c.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
        c.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT |
        c.VK_FORMAT_FEATURE_TRANSFER_SRC_BIT | c.VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
    if (features.optimalTilingFeatures & required != required) return error.Vulkan;
    const family = graphicsFamily(physical) orelse return error.Vulkan;
    const priority: f32 = 1;
    const queue: c.VkDeviceQueueCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = family,
        .queueCount = 1,
        .pQueuePriorities = &priority,
    };
    var info: c.VkDeviceCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &queue,
    };
    gpu.interop = dma.configure(gpu, physical, &info);
    if (gpu.bound != null) {
        if (!gpu.interop) return error.Vulkan;
    } else if (std.c.getenv("REDIWM_RENDER_DRM_DEVICE")) |requested| {
        const node: [*:0]const u8 = &gpu.node;
        if (requested[0] != 0 and (!gpu.interop or std.mem.orderZ(u8, requested, node) != .eq)) return error.Vulkan;
    }
    var device: c.VkDevice = undefined;
    try check(c.vkCreateDevice(physical, &info, null, &device), "vkCreateDevice");
    gpu.device = device;
    gpu.physical = physical;
    gpu.upload_linear = features.optimalTilingFeatures & c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT != 0;
    gpu.family = family;
    gpu.limits = props.limits;
    try createQueue(gpu);
    const name: [*:0]const u8 = @ptrCast(&props.deviceName);
    std.debug.print("native Vulkan renderer: {s}\n", .{std.mem.span(name)});
}

fn createQueue(gpu: *Graphics) Fault!void {
    const device = gpu.device;
    const fence: c.VkFenceCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    try check(c.vkCreateFence(device, &fence, null, &gpu.completion), "vkCreateFence");
    if (gpu.interop) gpu.interop = dma.init(gpu);
    c.vkGetPhysicalDeviceMemoryProperties(gpu.physical, &gpu.memory);
    c.vkGetDeviceQueue(device, gpu.family, 0, &gpu.queue);
    const pool: c.VkCommandPoolCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = gpu.family };
    try check(c.vkCreateCommandPool(device, &pool, null, &gpu.pool), "vkCreateCommandPool");
    const allocate: c.VkCommandBufferAllocateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = gpu.pool,
        .level = c.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };
    try check(c.vkAllocateCommandBuffers(device, &allocate, &gpu.commands), "vkAllocateCommandBuffers");
}

fn openDevice(gpu: *Graphics) Fault!void {
    var count: u32 = 0;
    try check(c.vkEnumeratePhysicalDevices(gpu.instance, &count, null), "vkEnumeratePhysicalDevices");
    const devices = alloc.alloc(c.VkPhysicalDevice, count) catch return error.Vulkan;
    defer alloc.free(devices);
    if (c.vkEnumeratePhysicalDevices(gpu.instance, &count, devices.ptr) != c.VK_SUCCESS) return error.Vulkan;
    if (gpu.bound) |bound| {
        const match = @import("native_vulkan_match.zig");
        var requested_dev: ?u64 = null;
        if (std.c.getenv("REDIWM_RENDER_DRM_DEVICE")) |requested| {
            if (requested[0] != 0) {
                var info: c.struct_stat = undefined;
                if (c.stat(requested, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFCHR) return error.Vulkan;
                requested_dev = info.st_rdev;
            }
        }
        if (!match.acceptsOverride(bound.render_dev, requested_dev)) return error.Vulkan;
        var choice: match.Selection = .{ .wanted = .{
            .primary_major = bound.primary_major, .primary_minor = bound.primary_minor,
            .render_major = bound.render_major, .render_minor = bound.render_minor,
        } };
        for (devices[0..count], 0..) |physical, index| choice.consider(index, dma.drmPair(physical));
        const index = choice.unique() orelse return error.Vulkan;
        // Failure on the one matched device is terminal. Never continue
        // through the unbound enumeration loop on a hybrid machine.
        try selectDevice(gpu, devices[index]);
        if (!gpu.interop) return error.Vulkan;
        std.debug.print("native Vulkan DRM card={d}:{d} render={d}:{d}\n", .{
            bound.primary_major, bound.primary_minor, bound.render_major, bound.render_minor,
        });
        return;
    }
    for (devices[0..count]) |physical| {
        // Once a device exists, a later failure ends the search.
        selectDevice(gpu, physical) catch |err| if (gpu.device != null) return err else continue;
        return;
    }
    return error.Vulkan;
}

fn createSampler(gpu: *Graphics, filter: c.VkFilter) Fault!c.VkSampler {
    const sampler: c.VkSamplerCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
        .minFilter = filter,
        .magFilter = filter,
        .addressModeU = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeV = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeW = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    };
    var result: c.VkSampler = null;
    try check(c.vkCreateSampler(gpu.device, &sampler, null, &result), "vkCreateSampler");
    return result;
}

pub fn polarSampler(gpu: *Graphics) Fault!c.VkSampler {
    if (gpu.polar_sampler == null) gpu.polar_sampler = try createSampler(gpu, c.VK_FILTER_LINEAR);
    return gpu.polar_sampler;
}

fn createLayouts(gpu: *Graphics) Fault!void {
    const device = gpu.device;
    gpu.sampler = try createSampler(gpu, c.VK_FILTER_NEAREST);
    var images: [2]c.VkDescriptorSetLayoutBinding = undefined;
    for (&images, 0..) |*image, i| image.* = .{
        .binding = @intCast(i),
        .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
        .descriptorCount = 1,
        .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT,
    };
    const uniforms: c.VkDescriptorSetLayoutBinding = .{
        .binding = 0,
        .descriptorType = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
        .descriptorCount = 1,
        .stageFlags = c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT,
    };
    var set: c.VkDescriptorSetLayoutCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = images.len,
        .pBindings = &images,
    };
    try check(c.vkCreateDescriptorSetLayout(device, &set, null, &gpu.sets[0]), "vkCreateDescriptorSetLayout");
    set.bindingCount = 1;
    set.pBindings = &uniforms;
    try check(c.vkCreateDescriptorSetLayout(device, &set, null, &gpu.sets[1]), "vkCreateDescriptorSetLayout");
    const layout: c.VkPipelineLayoutCreateInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = gpu.sets.len,
        .pSetLayouts = &gpu.sets,
    };
    try check(c.vkCreatePipelineLayout(device, &layout, null, &gpu.layout), "vkCreatePipelineLayout");
}

fn initialize(gpu: *Graphics) Fault!void {
    const app: c.VkApplicationInfo = .{
        .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "RediWM",
        .apiVersion = c.VK_API_VERSION_1_1,
    };
    const instance: c.VkInstanceCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    try check(c.vkCreateInstance(&instance, null, &gpu.instance), "vkCreateInstance");
    try openDevice(gpu);
    try createLayouts(gpu);
    try gpu.renderPass(pixel_format, false, .start, &gpu.pass);
    try gpu.buildPipeline(gpu.pass, c.SHADER_SHAPED, 0, true, &gpu.pipeline);
}

fn destroyDevice(gpu: *Graphics, device: c.VkDevice) void {
    _ = c.vkDeviceWaitIdle(device);
    gpu.pending = false;
    c.dma_finish(gpu.formats);
    dma.clearWaits(gpu);
    alloc.free(gpu.waits);
    alloc.free(gpu.stages);
    alloc.free(gpu.reads);
    c.vkDestroySemaphore(device, gpu.ready, null);
    c.vkDestroyFence(device, gpu.completion, null);
    c.vkDestroyCommandPool(device, gpu.pool, null);
    c.vkDestroyFramebuffer(device, gpu.framebuffer, null);
    c.vkDestroyFramebuffer(device, gpu.linear_frame, null);
    gpu.fp16.drop(device);
    for (&gpu.blurs) |*blur| blur.drop(device);
    for ([_]c.VkPipeline{ gpu.linear, gpu.linear_color, gpu.encode }) |pipeline| c.vkDestroyPipeline(device, pipeline, null);
    if (gpu.popup_strip != null) c.vkDestroyPipeline(device, gpu.popup_strip, null);
    for (gpu.sectors) |pipeline| if (pipeline != null) c.vkDestroyPipeline(device, pipeline, null);
    for ([_]c.VkRenderPass{ gpu.linear_pass, gpu.hdr_pass }) |pass| c.vkDestroyRenderPass(device, pass, null);
    c.vkDestroyDescriptorPool(device, gpu.descriptors, null);
    for (gpu.draws) |*slot| slot.drop(device);
    if (gpu.perimeter_dummy.handle != null) gpu.perimeter_dummy.drop(device);
    gpu.target.drop(device);
    memory.dropStaging(gpu);
    for ([_]c.VkPipeline{ gpu.pipeline, gpu.converted }) |pipeline| c.vkDestroyPipeline(device, pipeline, null);
    c.vkDestroyRenderPass(device, gpu.pass, null);
    c.vkDestroyPipelineLayout(device, gpu.layout, null);
    for (gpu.sets) |set| c.vkDestroyDescriptorSetLayout(device, set, null);
    if (gpu.polar_sampler != null) c.vkDestroySampler(device, gpu.polar_sampler, null);
    c.vkDestroySampler(device, gpu.sampler, null);
    c.vkDestroyDevice(device, null);
}

export fn vulkan_finish(graphics: ?*c.struct_graphics) void {
    const gpu = Graphics.from(graphics) orelse return;
    if (gpu.device) |device| destroyDevice(gpu, device);
    if (gpu.instance) |instance| c.vkDestroyInstance(instance, null);
    alloc.free(gpu.draws);
    alloc.destroy(gpu);
}

export fn vulkan_start(server: *Server) ?*c.struct_graphics {
    const gpu = alloc.create(Graphics) catch return null;
    gpu.* = .{};
    if (server.backend) |backend| {
        if (backend.*.vulkan_nodes) |nodes| {
            gpu.bound = nodes.*;
            gpu.supervised = server;
        }
    }
    const handle: *c.struct_graphics = @ptrCast(gpu);
    initialize(gpu) catch {
        const bound = gpu.bound != null;
        vulkan_finish(handle);
        if (!bound) std.debug.print("native Vulkan unavailable, using Pixman\n", .{});
        return null;
    };
    if (gpu.interop) gpu.formats = c.dma_start(server, handle);
    server.polar_ready = drawing.polarReady;
    return handle;
}

export fn vulkan_frame(server: *Server) bool {
    const gpu = Graphics.from(server.graphics) orelse return false;
    if (gpu.disabled) return false;
    drawing.compose(gpu, server, null, 0) catch {
        std.debug.print("native Vulkan frame failed, using Pixman\n", .{});
        gpu.disabled = true;
        // This path permanently disables the renderer. In contrast,
        // a rejected direct target in gpu_render can still be retried.
        gpu.reportFailure();
        server.polar_ready = null;
        server.damage = c.full_frame(server);
        return false;
    };
    return true;
}

export fn gpu_backdrops(graphics: ?*const c.struct_graphics) bool {
    const gpu: *const Graphics = @ptrCast(@alignCast(graphics orelse return false));
    return !gpu.disabled and !gpu.blur_failed;
}

export fn gpu_formats(graphics: ?*c.struct_graphics) ?*c.struct_dma_formats {
    const gpu = Graphics.from(graphics) orelse return null;
    return if (gpu.disabled) null else gpu.formats;
}

export fn gpu_render(server: *Server, target: ?*c.struct_gpu_image, head: c_uint, _: c.struct_rediwm_snap, hdr_white: f32) bool {
    if (gpu_formats(server.graphics) == null) return false;
    const gpu = Graphics.from(server.graphics).?;
    gpu.hdr_white = hdr_white;
    defer gpu.hdr_white = 0;
    drawing.compose(gpu, server, dma.Imported.from(target), head) catch return false;
    return true;
}

// Software fallback and CPU capture can outlive the last GPU draw.
export fn gpu_materialize(pixels: ?*c.pixman_image_t) bool {
    const texture = drawing.attachment(pixels) orelse return true;
    if (texture.copied) return true;
    drawing.readBack(texture, pixels) catch return false;
    texture.copied = true;
    return true;
}
