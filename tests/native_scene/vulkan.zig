// Runs the Vulkan renderer on a fake driver. Every call enters the trace
// with its arguments and structs, calls fail at random, and nothing may be
// destroyed twice, while in flight, or never. The expected hash was
// recorded from vulkan.c and vulkan_dma.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Pixels = c.pixman_image_t;
const Handle = ?*anyopaque;
const Result = c.VkResult;
// Original 49a3a2cd C trace with its original shader inputs: 2494194432409680261.
// Re-recorded independently from that same C implementation with only the
// integrated shared YUV shader sources/SPIR-V and program headers replaced.
// Unchanged 1e9e7cf2 Zig renderer with those inputs emits the same trace.
// See docs/plans/native-qualification.md (integrated shader replay).
// That full trace was 5902868542531136952. This one leaves out the culling
// queries, which reach no driver: ac0051c6, which emits the full trace, emits
// this one with only that line removed.
const recorded: u64 = 17878586292213602740;

const calls = trace.Log(enum { session, started, create, destroy, call, command, info, submit, fence, memory, offer, publish, frame, render, materialize, failed, hdr, pixels, stat });
const log = calls.log;

var prng: std.Random.DefaultPrng = undefined;
fn below(limit: u32) u32 {
    return prng.random().uintLessThan(u32, limit);
}
fn chance(one_in: u32) bool {
    return below(one_in) == 0;
}

// Driver state.
const Physical = struct { version: u32, features: u32, families: u32, graphics: u32, missing: u32, render: bool, semaphores: u32 };
const Kind = enum { instance, device, fence, command_pool, sampler, set_layout, layout, pass, descriptor_pool, image, view, framebuffer, buffer, semaphore, module, pipeline, memory };
var physicals: [3]Physical = undefined;
var physical_count: u32 = 0;
var trouble: u32 = 1000;
var objects: std.AutoHashMapUnmanaged(usize, Kind) = .empty;
var next_handle: usize = 1;
var in_flight = false;
var wait_failed = false;
// The C renderer keeps the old capacity after a failed staging allocation
// and then writes through a null mapping, so such a session ends here.
var staging_lost = false;
var staging: [1 << 16]u8 = undefined;
var staging_size: usize = 0;
const SectorProbe = struct {
    readback_byte: u8 = 0x35,
    linear: usize = 0,
    bound: usize = 0,
    writes: usize = 0,
    block: c.struct_shaped_uniforms = .{},
};
var sector_probe: ?SectorProbe = null;
var readback: ?struct { offset: usize, bytes: usize } = null;
var limits: c.VkPhysicalDeviceLimits = undefined;

fn digest(bytes: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(3, bytes));
}
fn number(handle: anytype) usize {
    return @intFromPtr(handle);
}
fn same(comptime T: type, id: usize) T {
    return @ptrFromInt(id);
}
fn fail(name: []const u8) bool {
    log(.call, .{name.len});
    trace.mix(name, .{});
    return chance(trouble);
}
fn problem(comptime text: []const u8, value: anytype) noreturn {
    std.debug.panic(text, .{value});
}

// Mix every scalar and handle. Arrays behind pointers are mixed by the call
// that knows their length, extension structs by their type.
fn walk(value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .float, .bool => trace.mix("", .{value}),
        .array => for (value) |item| walk(item),
        .optional => |optional| {
            const child = @typeInfo(optional.child);
            if (child == .pointer and @typeInfo(child.pointer.child) == .@"opaque" and child.pointer.child != anyopaque) {
                trace.mix("handle", .{number(value)});
            } else trace.mix("pointer", .{value != null});
        },
        .pointer => trace.mix("pointer", .{number(value) != 0}),
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names) |name| walk(@field(value, name));
            if (@hasField(T, "pNext")) chain(value.pNext);
        },
        else => {},
    }
}
fn chain(next: ?*const anyopaque) void {
    const base: *const c.VkBaseInStructure = @ptrCast(@alignCast(next orelse return));
    switch (base.sType) {
        c.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO => walk(as(c.VkExportSemaphoreCreateInfo, next)),
        c.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO => walk(as(c.VkExternalMemoryImageCreateInfo, next)),
        c.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT => {
            const info = as(c.VkImageDrmFormatModifierExplicitCreateInfoEXT, next);
            walk(info);
            for (info.pPlaneLayouts[0..info.drmFormatModifierPlaneCount]) |plane| walk(plane);
        },
        c.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO => walk(as(c.VkMemoryDedicatedAllocateInfo, next)),
        c.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR => {
            var info = as(c.VkImportMemoryFdInfoKHR, next);
            expect(info.fd >= 0) catch problem("bad descriptor {d}", info.fd);
            info.fd = 0;
            walk(info);
        },
        c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO => walk(as(c.VkPhysicalDeviceExternalImageFormatInfo, next)),
        c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT => walk(as(c.VkPhysicalDeviceImageDrmFormatModifierInfoEXT, next)),
        else => |kind| problem("unexpected extension struct {d}", kind),
    }
}
fn as(comptime T: type, next: ?*const anyopaque) T {
    return @as(*const T, @ptrCast(@alignCast(next.?))).*;
}

fn add(kind: Kind) usize {
    const id = next_handle;
    next_handle += 1;
    objects.put(std.testing.allocator, id, kind) catch unreachable;
    log(.create, .{ id, @backingInt(kind) });
    return id;
}
fn remove(kind: Kind, id: usize) void {
    log(.destroy, .{ id, @backingInt(kind) });
    if (id == 0) return;
    const entry = objects.fetchRemove(id) orelse problem("object {d} destroyed twice", id);
    if (entry.value != kind) problem("wrong type for object {d}", id);
    if (in_flight and !wait_failed) problem("object {d} destroyed in flight", id);
}
fn known(kind: Kind, handle: anytype) void {
    const id = number(handle);
    if (id != 0 and objects.get(id) != kind) problem("dead object {d}", id);
}

fn creator(comptime name: []const u8, comptime Info: type, comptime kind: Kind) void {
    @export(&struct {
        fn f(_: c.VkDevice, info: *const Info, _: ?*const anyopaque, out: *Handle) callconv(.c) Result {
            details(info);
            if (fail(name)) {
                if (kind == .buffer) staging_lost = true;
                return c.VK_ERROR_OUT_OF_HOST_MEMORY;
            }
            if (kind == .buffer) staging_size = @intCast(info.size);
            out.* = same(Handle, add(kind));
            if (kind == .sampler) {
                if (sector_probe) |*probe| {
                    if (info.minFilter == c.VK_FILTER_LINEAR and info.magFilter == c.VK_FILTER_LINEAR)
                        probe.linear = number(out.*);
                }
            }
            return c.VK_SUCCESS;
        }
    }.f, .{ .name = name });
}
fn destroyer(comptime name: []const u8, comptime kind: Kind) void {
    @export(&struct {
        fn f(_: c.VkDevice, object: Handle, _: ?*const anyopaque) callconv(.c) void {
            remove(kind, number(object));
        }
    }.f, .{ .name = name });
}
comptime {
    creator("vkCreateFence", c.VkFenceCreateInfo, .fence);
    creator("vkCreateCommandPool", c.VkCommandPoolCreateInfo, .command_pool);
    creator("vkCreateSampler", c.VkSamplerCreateInfo, .sampler);
    creator("vkCreateDescriptorSetLayout", c.VkDescriptorSetLayoutCreateInfo, .set_layout);
    creator("vkCreatePipelineLayout", c.VkPipelineLayoutCreateInfo, .layout);
    creator("vkCreateRenderPass", c.VkRenderPassCreateInfo, .pass);
    creator("vkCreateDescriptorPool", c.VkDescriptorPoolCreateInfo, .descriptor_pool);
    creator("vkCreateImage", c.VkImageCreateInfo, .image);
    creator("vkCreateImageView", c.VkImageViewCreateInfo, .view);
    creator("vkCreateFramebuffer", c.VkFramebufferCreateInfo, .framebuffer);
    creator("vkCreateBuffer", c.VkBufferCreateInfo, .buffer);
    creator("vkCreateSemaphore", c.VkSemaphoreCreateInfo, .semaphore);
    creator("vkCreateShaderModule", c.VkShaderModuleCreateInfo, .module);
    destroyer("vkDestroyFence", .fence);
    destroyer("vkDestroyCommandPool", .command_pool);
    destroyer("vkDestroySampler", .sampler);
    destroyer("vkDestroyDescriptorSetLayout", .set_layout);
    destroyer("vkDestroyPipelineLayout", .layout);
    destroyer("vkDestroyRenderPass", .pass);
    destroyer("vkDestroyDescriptorPool", .descriptor_pool);
    destroyer("vkDestroyImage", .image);
    destroyer("vkDestroyImageView", .view);
    destroyer("vkDestroyFramebuffer", .framebuffer);
    destroyer("vkDestroyBuffer", .buffer);
    destroyer("vkDestroySemaphore", .semaphore);
    destroyer("vkDestroyShaderModule", .module);
    destroyer("vkDestroyPipeline", .pipeline);
    destroyer("vkFreeMemory", .memory);
}

// The arrays behind each create info.
fn details(info: anytype) void {
    const T = @typeInfo(@TypeOf(info)).pointer.child;
    log(.info, .{info.sType});
    walk(info.*);
    switch (T) {
        c.VkDescriptorSetLayoutCreateInfo => for (info.pBindings[0..info.bindingCount]) |binding| walk(binding),
        c.VkPipelineLayoutCreateInfo => for (info.pSetLayouts[0..info.setLayoutCount]) |layout| known(.set_layout, layout),
        c.VkRenderPassCreateInfo => {
            walk(info.pAttachments[0]);
            walk(info.pSubpasses[0]);
            walk(info.pSubpasses[0].pColorAttachments[0]);
            walk(info.pDependencies[0]);
        },
        c.VkDescriptorPoolCreateInfo => for (info.pPoolSizes[0..info.poolSizeCount]) |size| walk(size),
        c.VkImageViewCreateInfo => known(.image, info.image),
        c.VkFramebufferCreateInfo => {
            known(.pass, info.renderPass);
            known(.view, info.pAttachments[0]);
            walk(info.pAttachments[0]);
        },
        c.VkShaderModuleCreateInfo => trace.mix("code", .{digest(std.mem.sliceAsBytes(info.pCode[0 .. info.codeSize / 4]))}),
        else => {},
    }
}

export fn vkCreateInstance(info: *const c.VkInstanceCreateInfo, _: ?*const anyopaque, out: *Handle) Result {
    walk(info.*);
    walk(info.pApplicationInfo.*);
    trace.mix(std.mem.span(info.pApplicationInfo.*.pApplicationName), .{});
    if (fail("vkCreateInstance")) return c.VK_ERROR_INCOMPATIBLE_DRIVER;
    out.* = same(Handle, add(.instance));
    return c.VK_SUCCESS;
}
export fn vkDestroyInstance(instance: Handle, _: ?*const anyopaque) void {
    remove(.instance, number(instance));
}
export fn vkEnumeratePhysicalDevices(_: Handle, count: *u32, out: ?[*]Handle) Result {
    if (out) |list| for (list[0..physical_count], 1..) |*physical, id| {
        physical.* = same(Handle, id);
    };
    count.* = physical_count;
    return if (fail("vkEnumeratePhysicalDevices")) c.VK_ERROR_INITIALIZATION_FAILED else c.VK_SUCCESS;
}
fn device(physical: Handle) *const Physical {
    return &physicals[number(physical) - 1];
}
export fn vkGetPhysicalDeviceProperties(physical: Handle, out: *c.VkPhysicalDeviceProperties) void {
    log(.call, .{number(physical)});
    out.* = std.mem.zeroes(c.VkPhysicalDeviceProperties);
    out.apiVersion = device(physical).version;
    out.deviceName[0..5].* = "fake\x00".*;
    out.limits = limits;
}
export fn vkGetPhysicalDeviceProperties2(physical: Handle, out: *c.VkPhysicalDeviceProperties2) void {
    const drm: *c.VkPhysicalDeviceDrmPropertiesEXT = @ptrCast(@alignCast(out.pNext));
    log(.call, .{ number(physical), out.sType, drm.sType });
    drm.hasRender = @intFromBool(device(physical).render);
    drm.renderMinor = 127 + @as(i64, @intCast(number(physical)));
}
export fn vkGetPhysicalDeviceFormatProperties(physical: Handle, format: c.VkFormat, out: *c.VkFormatProperties) void {
    log(.call, .{ number(physical), format });
    out.* = .{ .optimalTilingFeatures = if (format == c.VK_FORMAT_R16G16B16A16_SFLOAT and chance(6)) 0 else device(physical).features };
}
export fn vkGetPhysicalDeviceQueueFamilyProperties(physical: Handle, count: *u32, out: ?[*]c.VkQueueFamilyProperties) void {
    log(.call, .{ number(physical), out != null });
    count.* = device(physical).families;
    if (out) |list| for (list[0..count.*], 0..) |*family, i| {
        family.* = .{ .queueFlags = if (i == device(physical).graphics) c.VK_QUEUE_GRAPHICS_BIT | c.VK_QUEUE_COMPUTE_BIT else c.VK_QUEUE_TRANSFER_BIT, .queueCount = 1 };
    };
}
export fn vkGetPhysicalDeviceMemoryProperties(physical: Handle, out: *c.VkPhysicalDeviceMemoryProperties) void {
    log(.call, .{number(physical)});
    out.* = std.mem.zeroes(c.VkPhysicalDeviceMemoryProperties);
    out.memoryTypeCount = 4;
    out.memoryTypes[0].propertyFlags = c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
    out.memoryTypes[1].propertyFlags = c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    out.memoryTypes[2].propertyFlags = c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    out.memoryTypes[3].propertyFlags = c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
}
const extension_names = [_][:0]const u8{
    "VK_EXT_unrelated",            "VK_KHR_external_memory_fd",  "VK_EXT_external_memory_dma_buf", "VK_EXT_image_drm_format_modifier",
    "VK_EXT_queue_family_foreign", "VK_EXT_physical_device_drm", "VK_KHR_external_semaphore_fd",   "VK_KHR_image_format_list",
};
export fn vkEnumerateDeviceExtensionProperties(physical: Handle, _: ?[*:0]const u8, count: *u32, out: ?[*]c.VkExtensionProperties) Result {
    count.* = extension_names.len;
    if (out) |list| for (list[0..extension_names.len], extension_names, 0..) |*entry, name, i| {
        entry.* = std.mem.zeroes(c.VkExtensionProperties);
        if (device(physical).missing != i) for (name, 0..) |letter, at| {
            entry.extensionName[at] = @intCast(letter);
        };
    };
    return if (fail("vkEnumerateDeviceExtensionProperties")) c.VK_ERROR_OUT_OF_HOST_MEMORY else c.VK_SUCCESS;
}
export fn vkGetPhysicalDeviceExternalSemaphoreProperties(physical: Handle, query: *const c.VkPhysicalDeviceExternalSemaphoreInfo, out: *c.VkExternalSemaphoreProperties) void {
    log(.call, .{ number(physical), query.handleType, out.sType });
    out.externalSemaphoreFeatures = device(physical).semaphores;
}
export fn vkGetPhysicalDeviceFormatProperties2(_: Handle, format: c.VkFormat, out: *c.VkFormatProperties2) void {
    const list: *c.VkDrmFormatModifierPropertiesListEXT = @ptrCast(@alignCast(out.pNext));
    log(.call, .{ format, out.sType, list.sType, list.pDrmFormatModifierProperties != null });
    list.drmFormatModifierCount = if (format == c.VK_FORMAT_R8G8B8A8_UNORM) 0 else 5;
    if (list.pDrmFormatModifierProperties != null) for (0..5) |i| {
        list.pDrmFormatModifierProperties[i] = .{ .drmFormatModifier = i * 0x1_0000_0002, .drmFormatModifierPlaneCount = @intCast(i + 1) };
    };
}
export fn vkGetPhysicalDeviceImageFormatProperties2(_: Handle, info: *const c.VkPhysicalDeviceImageFormatInfo2, out: *c.VkImageFormatProperties2) Result {
    walk(info.*);
    const external: *c.VkExternalImageFormatProperties = @ptrCast(@alignCast(out.pNext));
    log(.call, .{ out.sType, external.sType });
    external.externalMemoryProperties.externalMemoryFeatures = if (chance(20)) 0 else c.VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT;
    out.imageFormatProperties.maxExtent = .{ .width = 16, .height = if (chance(20)) 11 else 12, .depth = 1 };
    return if (fail("vkGetPhysicalDeviceImageFormatProperties2")) c.VK_ERROR_FORMAT_NOT_SUPPORTED else c.VK_SUCCESS;
}

export fn vkCreateDevice(physical: Handle, info: *const c.VkDeviceCreateInfo, _: ?*const anyopaque, out: *Handle) Result {
    log(.create, .{number(physical)});
    walk(info.*);
    walk(info.pQueueCreateInfos[0]);
    walk(info.pQueueCreateInfos[0].pQueuePriorities[0]);
    for (0..info.enabledExtensionCount) |i| trace.mix(std.mem.span(info.ppEnabledExtensionNames[i]), .{});
    if (fail("vkCreateDevice")) return c.VK_ERROR_INITIALIZATION_FAILED;
    out.* = same(Handle, add(.device));
    return c.VK_SUCCESS;
}
export fn vkDestroyDevice(handle: Handle, _: ?*const anyopaque) void {
    remove(.device, number(handle));
    if (objects.count() != 1) problem("{d} objects outlive the device", objects.count() - 1);
}
export fn vkDeviceWaitIdle(_: Handle) Result {
    in_flight = false;
    return if (fail("vkDeviceWaitIdle")) c.VK_ERROR_DEVICE_LOST else c.VK_SUCCESS;
}
export fn vkGetDeviceQueue(_: Handle, family: u32, index: u32, out: *Handle) void {
    log(.call, .{ family, index });
    out.* = same(Handle, 77);
}
const procedures = struct {
    pub fn vkGetMemoryFdPropertiesKHR(_: Handle, kind: c.VkExternalMemoryHandleTypeFlagBits, fd: c_int, out: *c.VkMemoryFdPropertiesKHR) callconv(.c) Result {
        log(.memory, .{ kind, fd >= 0, out.sType });
        out.memoryTypeBits = if (chance(20)) 1 else 12;
        return if (fail("vkGetMemoryFdPropertiesKHR")) c.VK_ERROR_INVALID_EXTERNAL_HANDLE else c.VK_SUCCESS;
    }
    pub fn vkGetSemaphoreFdKHR(_: Handle, info: *const c.VkSemaphoreGetFdInfoKHR, out: *c_int) callconv(.c) Result {
        walk(info.*);
        known(.semaphore, info.semaphore);
        if (fail("vkGetSemaphoreFdKHR")) return c.VK_ERROR_TOO_MANY_OBJECTS;
        out.* = std.c.dup(2);
        return c.VK_SUCCESS;
    }
    pub fn vkImportSemaphoreFdKHR(_: Handle, info: *const c.VkImportSemaphoreFdInfoKHR) callconv(.c) Result {
        log(.fence, .{ number(info.semaphore), info.flags, info.handleType, info.fd >= 0, info.sType });
        known(.semaphore, info.semaphore);
        if (fail("vkImportSemaphoreFdKHR")) return c.VK_ERROR_INVALID_EXTERNAL_HANDLE;
        _ = std.c.close(info.fd);
        return c.VK_SUCCESS;
    }
};
export fn vkGetDeviceProcAddr(_: Handle, raw: [*:0]const u8) ?*const anyopaque {
    const absent = fail(std.mem.span(raw));
    inline for (@typeInfo(procedures).@"struct".decl_names) |name| {
        if (std.mem.eql(u8, std.mem.span(raw), name)) return if (absent) null else @ptrCast(&@field(procedures, name));
    }
    unreachable;
}

export fn vkAllocateMemory(_: Handle, info: *const c.VkMemoryAllocateInfo, _: ?*const anyopaque, out: *Handle) Result {
    log(.memory, .{ info.allocationSize, info.memoryTypeIndex });
    walk(info.*);
    if (fail("vkAllocateMemory")) {
        if (info.memoryTypeIndex == 2 and info.pNext == null) staging_lost = true;
        return c.VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }
    if (info.pNext != null) _ = std.c.close(as(c.VkImportMemoryFdInfoKHR, info.pNext).fd);
    out.* = same(Handle, add(.memory));
    return c.VK_SUCCESS;
}
export fn vkGetImageMemoryRequirements(_: Handle, image: Handle, out: *c.VkMemoryRequirements) void {
    known(.image, image);
    out.* = .{ .size = 4096 + number(image), .alignment = 64, .memoryTypeBits = if (chance(trouble)) 5 else 15 };
}
export fn vkGetBufferMemoryRequirements(_: Handle, buffer: Handle, out: *c.VkMemoryRequirements) void {
    known(.buffer, buffer);
    out.* = .{ .size = staging_size, .alignment = 64, .memoryTypeBits = 15 };
}
export fn vkBindImageMemory(_: Handle, image: Handle, memory: Handle, offset: u64) Result {
    known(.image, image);
    known(.memory, memory);
    log(.memory, .{ number(image), number(memory), offset });
    return if (fail("vkBindImageMemory")) c.VK_ERROR_OUT_OF_DEVICE_MEMORY else c.VK_SUCCESS;
}
export fn vkBindBufferMemory(_: Handle, buffer: Handle, memory: Handle, offset: u64) Result {
    known(.buffer, buffer);
    log(.memory, .{ number(buffer), number(memory), offset });
    if (!fail("vkBindBufferMemory")) return c.VK_SUCCESS;
    staging_lost = true;
    return c.VK_ERROR_OUT_OF_DEVICE_MEMORY;
}
export fn vkMapMemory(_: Handle, memory: Handle, offset: u64, size: u64, flags: u32, out: *?*anyopaque) Result {
    known(.memory, memory);
    log(.memory, .{ offset, size, flags });
    if (fail("vkMapMemory")) {
        staging_lost = true;
        return c.VK_ERROR_MEMORY_MAP_FAILED;
    }
    if (size != staging_size or size > staging.len) problem("bad mapping of {d} bytes", size);
    @memset(&staging, 0xaa);
    out.* = &staging;
    return c.VK_SUCCESS;
}
export fn vkUnmapMemory(_: Handle, memory: Handle) void {
    known(.memory, memory);
    log(.memory, .{number(memory)});
}

export fn vkAllocateCommandBuffers(_: Handle, info: *const c.VkCommandBufferAllocateInfo, out: *Handle) Result {
    walk(info.*);
    known(.command_pool, info.commandPool);
    if (fail("vkAllocateCommandBuffers")) return c.VK_ERROR_OUT_OF_HOST_MEMORY;
    out.* = same(Handle, 78);
    return c.VK_SUCCESS;
}
export fn vkResetCommandPool(_: Handle, pool: Handle, flags: u32) Result {
    if (in_flight) problem("command pool {d} reset in flight", number(pool));
    trace.mix("reset", .{flags});
    return if (fail("vkResetCommandPool")) c.VK_ERROR_OUT_OF_DEVICE_MEMORY else c.VK_SUCCESS;
}
export fn vkResetDescriptorPool(_: Handle, pool: Handle, flags: u32) Result {
    known(.descriptor_pool, pool);
    trace.mix("reset", .{flags});
    return if (fail("vkResetDescriptorPool")) c.VK_ERROR_OUT_OF_DEVICE_MEMORY else c.VK_SUCCESS;
}
export fn vkAllocateDescriptorSets(_: Handle, info: *const c.VkDescriptorSetAllocateInfo, out: [*]Handle) Result {
    walk(info.*);
    known(.descriptor_pool, info.descriptorPool);
    for (info.pSetLayouts[0..info.descriptorSetCount]) |layout| known(.set_layout, layout);
    if (fail("vkAllocateDescriptorSets") or info.descriptorPool == null) return c.VK_ERROR_OUT_OF_POOL_MEMORY;
    for (out[0..info.descriptorSetCount]) |*set| {
        set.* = same(Handle, next_handle);
        next_handle += 1;
    }
    return c.VK_SUCCESS;
}
export fn vkUpdateDescriptorSets(_: Handle, count: u32, writes: [*]const c.VkWriteDescriptorSet, copies: u32, _: ?*const anyopaque) void {
    log(.call, .{ count, copies });
    for (writes[0..count]) |*write| {
        walk(write.*);
        if (write.pImageInfo != null) {
            known(.view, write.pImageInfo[0].imageView);
            if (sector_probe) |*probe| probe.bound = number(write.pImageInfo[0].sampler);
            walk(write.pImageInfo[0]);
        }
        if (write.pBufferInfo != null) {
            const buffer = write.pBufferInfo[0];
            known(.buffer, buffer.buffer);
            walk(buffer);
            // Uniforms are complete before their set is written.
            mixBytes(buffer.offset, buffer.range);
            if (strip_probe) |*probe| {
                if (probe.check_owner and buffer.range == @sizeOf(c.struct_shaped_uniforms)) {
                    probe.shaped += 1;
                    if (probe.shaped == 2) probe.controls_view = number(writes[0].pImageInfo[0].imageView);
                }
                if (buffer.range == @sizeOf(c.struct_ribbon_uniforms)) {
                    if (probe.check_owner) probe.strip_view = number(writes[0].pImageInfo[0].imageView);
                    probe.writes += 1;
                    @memcpy(std.mem.asBytes(&probe.params), staging[@intCast(buffer.offset)..][0..@sizeOf(c.struct_ribbon_uniforms)]);
                }
            }
            if (sector_probe) |*probe| {
                if (buffer.range == @sizeOf(c.struct_shaped_uniforms)) {
                    probe.writes += 1;
                    @memcpy(std.mem.asBytes(&probe.block), staging[@intCast(buffer.offset)..][0..@sizeOf(c.struct_shaped_uniforms)]);
                }
            }
        }
    }
}
export fn vkCreateGraphicsPipelines(_: Handle, cache: Handle, count: u32, info: *const c.VkGraphicsPipelineCreateInfo, _: ?*const anyopaque, out: *Handle) Result {
    log(.info, .{ number(cache), count });
    walk(info.*);
    known(.pass, info.renderPass);
    known(.layout, info.layout);
    for (info.pStages[0..info.stageCount]) |stage| {
        known(.module, stage.module);
        walk(stage);
    }
    if (strip_probe) |*probe| {
        if (info.pVertexInputState.*.pVertexBindingDescriptions[0].stride == 16) probe.pipelines += 1;
    }
    walk(info.pVertexInputState.*.pVertexBindingDescriptions[0]);
    walk(info.pVertexInputState.*.pVertexAttributeDescriptions[0]);
    walk(info.pInputAssemblyState.*);
    walk(info.pRasterizationState.*);
    walk(info.pColorBlendState.*.pAttachments[0]);
    if (fail("vkCreateGraphicsPipelines")) return c.VK_ERROR_OUT_OF_DEVICE_MEMORY;
    out.* = same(Handle, add(.pipeline));
    return c.VK_SUCCESS;
}

export fn vkWaitForFences(_: Handle, count: u32, fences: [*]const Handle, all: u32, timeout: u64) Result {
    known(.fence, fences[0]);
    log(.fence, .{ count, all, timeout == std.math.maxInt(u64) });
    if (fail("vkWaitForFences")) {
        wait_failed = true;
        return c.VK_ERROR_DEVICE_LOST;
    }
    in_flight = false;
    return c.VK_SUCCESS;
}
export fn vkResetFences(_: Handle, count: u32, fences: [*]const Handle) Result {
    known(.fence, fences[0]);
    log(.fence, .{count});
    return if (fail("vkResetFences")) c.VK_ERROR_OUT_OF_DEVICE_MEMORY else c.VK_SUCCESS;
}
export fn vkQueueSubmit(queue: Handle, count: u32, info: *const c.VkSubmitInfo, fence: Handle) Result {
    log(.submit, .{ number(queue), count, info.waitSemaphoreCount, info.signalSemaphoreCount });
    if (in_flight) problem("submission of {d} while in flight", count);
    walk(info.*);
    known(.fence, fence);
    for (0..info.waitSemaphoreCount) |i| {
        known(.semaphore, info.pWaitSemaphores[i]);
        trace.mix("wait", .{ number(info.pWaitSemaphores[i]), info.pWaitDstStageMask[i] });
    }
    walk(info.pCommandBuffers[0]);
    if (info.signalSemaphoreCount != 0) walk(info.pSignalSemaphores[0]);
    if (fail("vkQueueSubmit")) return c.VK_ERROR_DEVICE_LOST;
    in_flight = true;
    if (readback) |copy| for (staging[copy.offset..][0..copy.bytes], 0..) |*byte, i| {
        byte.* = if (sector_probe) |probe| probe.readback_byte else @truncate(i * 31 + i / 7 + next_handle);
    };
    readback = null;
    return c.VK_SUCCESS;
}
export fn vkBeginCommandBuffer(_: Handle, info: *const c.VkCommandBufferBeginInfo) Result {
    readback = null;
    walk(info.*);
    return if (fail("vkBeginCommandBuffer")) c.VK_ERROR_OUT_OF_HOST_MEMORY else c.VK_SUCCESS;
}
export fn vkEndCommandBuffer(_: Handle) Result {
    return if (fail("vkEndCommandBuffer")) c.VK_ERROR_OUT_OF_HOST_MEMORY else c.VK_SUCCESS;
}

export fn vkCmdPipelineBarrier(_: Handle, from: u32, to: u32, flags: u32, memories: u32, memory: ?*const c.VkMemoryBarrier, buffers: u32, _: ?*const anyopaque, images: u32, image: ?*const c.VkImageMemoryBarrier) void {
    log(.command, .{ from, to, flags, memories, buffers, images });
    if (memory) |barrier| walk(barrier.*);
    if (image) |barrier| {
        known(.image, barrier.image);
        walk(barrier.*);
    }
}
export fn vkCmdCopyBufferToImage(_: Handle, buffer: Handle, image: Handle, layout: u32, count: u32, copy: *const c.VkBufferImageCopy) void {
    known(.buffer, buffer);
    known(.image, image);
    log(.command, .{ number(image), layout, count });
    walk(copy.*);
    if (strip_probe) |*probe| probe.uploads += 1;
    mixBytes(copy.bufferOffset, @as(u64, copy.imageExtent.width) * copy.imageExtent.height * 4);
}
export fn vkCmdCopyImageToBuffer(_: Handle, image: Handle, layout: u32, buffer: Handle, count: u32, copy: *const c.VkBufferImageCopy) void {
    known(.buffer, buffer);
    known(.image, image);
    log(.command, .{ number(image), layout, count });
    walk(copy.*);
    readback = .{ .offset = @intCast(copy.bufferOffset), .bytes = @as(usize, copy.imageExtent.width) * copy.imageExtent.height * 4 };
    if (readback.?.offset + readback.?.bytes > staging_size) problem("readback past {d}", staging_size);
}
var blur_draws: usize = 0;
export fn vkCmdCopyImage(_: Handle, source: Handle, from: u32, destination: Handle, to: u32, count: u32, copy: *const c.VkImageCopy) void {
    known(.image, source);
    known(.image, destination);
    log(.command, .{ number(source), from, number(destination), to, count });
    walk(copy.*);
    if (copy.srcOffset.x < 0 or copy.srcOffset.y < 0 or copy.dstOffset.x < 0 or copy.dstOffset.y < 0) problem("copy from {d}", copy.srcOffset.x);
    blur_draws += 1;
}
export fn vkCmdBeginRenderPass(_: Handle, info: *const c.VkRenderPassBeginInfo, contents: u32) void {
    known(.pass, info.renderPass);
    known(.framebuffer, info.framebuffer);
    log(.command, .{contents});
    walk(info.*);
    for (info.pClearValues[0].color.float32) |value| trace.mix("clear", .{value});
}
export fn vkCmdEndRenderPass(_: Handle) void {
    log(.command, .{});
}
export fn vkCmdSetViewport(_: Handle, first: u32, count: u32, viewport: *const c.VkViewport) void {
    log(.command, .{ first, count });
    walk(viewport.*);
}
export fn vkCmdSetScissor(_: Handle, first: u32, count: u32, area: *const c.VkRect2D) void {
    log(.command, .{ first, count });
    if (strip_probe) |*probe| probe.scissor = area.*;
    walk(area.*);
}
export fn vkCmdBindVertexBuffers(_: Handle, first: u32, count: u32, buffers: [*]const Handle, offsets: [*]const u64) void {
    known(.buffer, buffers[0]);
    log(.command, .{ first, count, offsets[0] });
    if (strip_probe) |*probe| {
        probe.vertex_offset = offsets[0];
        if (offsets[0] != 0) {
            const offset: usize = @intCast(offsets[0]);
            @memcpy(std.mem.asBytes(&probe.vertices), staging[offset..][0..@sizeOf(@TypeOf(probe.vertices))]);
        }
    }
    mixBytes(offsets[0], 32);
}
export fn vkCmdBindPipeline(_: Handle, point: u32, pipeline: Handle) void {
    known(.pipeline, pipeline);
    log(.command, .{ point, number(pipeline) });
}
export fn vkCmdBindDescriptorSets(_: Handle, point: u32, layout: Handle, first: u32, count: u32, sets: [*]const Handle, dynamic: u32, _: ?*const u32) void {
    known(.layout, layout);
    log(.command, .{ point, first, count, dynamic, number(sets[0]), number(sets[1]) });
}
export fn vkCmdDraw(_: Handle, vertices: u32, instances: u32, vertex: u32, instance: u32) void {
    if (strip_probe) |*probe| {
        if (vertices == 6 or vertices == 10) {
            probe.draws += 1;
            probe.before = probe.quad_count;
            probe.clip = probe.scissor;
        } else if (vertices == 4) {
            if (probe.check_owner and probe.vertex_offset != 0) problem("quad retained vertex offset {d}", probe.vertex_offset);
            probe.quad_count += 1;
        }
    }
    log(.command, .{ vertices, instances, vertex, instance });
}
fn mixBytes(offset: u64, length: u64) void {
    if (offset + length > staging_size) problem("read past {d}", staging_size);
    trace.mix("bytes", .{ offset, digest(staging[@intCast(offset)..][0..@intCast(length)]) });
}

// Kernel calls. Only render node paths and DMA-BUF descriptors get here.
export fn stat(path: [*:0]const u8, out: *c.struct_stat) c_int {
    log(.stat, .{0});
    trace.mix(std.mem.span(path), .{});
    out.* = std.mem.zeroes(c.struct_stat);
    out.st_mode = if (chance(20)) c.S_IFREG else c.S_IFCHR;
    return if (chance(20)) -1 else 0;
}
export fn fstat(fd: c_int, out: *c.struct_stat) c_int {
    log(.stat, .{fd});
    out.* = std.mem.zeroes(c.struct_stat);
    out.st_ino = if (chance(40)) 1 else 2;
    return if (chance(80)) -1 else 0;
}
export fn ioctl(fd: c_int, request: c_ulong, ...) c_int {
    var arguments = @cVaStart();
    defer @cVaEnd(&arguments);
    const file = @cVaArg(&arguments, *extern struct { flags: u32, fd: c_int });
    log(.fence, .{ fd >= 0, @as(u32, @truncate(request)), file.flags, file.fd });
    if (chance(trouble)) return -1;
    file.fd = std.c.dup(2);
    return 0;
}

// The rest of the server.
var word: [2]u64 align(16) = undefined;
extern fn gpu_enumerate(graphics: ?*c.struct_graphics, formats: ?*c.struct_dma_formats) ?[*:0]const u8;
export fn dma_start(_: *Server, graphics: ?*c.struct_graphics) ?*c.struct_dma_formats {
    const path = gpu_enumerate(graphics, @ptrCast(&word));
    log(.started, .{path != null});
    if (path) |node| trace.mix(std.mem.span(node), .{});
    return if (path == null) null else @ptrCast(&word);
}
export fn dma_finish(formats: ?*c.struct_dma_formats) void {
    log(.started, .{formats != null});
}
export fn dma_offer(_: ?*c.struct_dma_formats, format: u32, modifier: u64) bool {
    log(.offer, .{ format, modifier });
    return !chance(200);
}
export fn dma_publish(_: ?*Server, target: c_int, fence: c_int) bool {
    log(.publish, .{ target >= 0, fence >= 0 });
    _ = std.c.close(fence);
    return !chance(30);
}
export fn color_uniforms(view: *const c.struct_scene_view, color: [*]f32, white: f32) bool {
    trace.mix("color", .{white});
    color[0..4].* = .{ 1, 2, white, view.item.content.opacity };
    return view.primary != 0;
}
// A pure query. Its answer shows in the uploads and draws; how often and in
// what order the renderer asks does not matter, so it is not recorded.
export fn draw_intersects(draw: *const c.struct_scene_draw, area: Box) bool {
    return draw.target.x < area.x + area.width and draw.target.x + draw.target.width > area.x;
}
export fn full_frame(server: *const Server) Box {
    return .{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) };
}
fn mixImage(image: ?*Pixels) void {
    const size: usize = @intCast(c.pixman_image_get_stride(image) * c.pixman_image_get_height(image));
    log(.pixels, .{ size, digest(std.mem.sliceAsBytes(c.pixman_image_get_data(image)[0 .. size / 4])) });
}

// Client images. The last ones came from a DMA-BUF.
const Client = struct { image: ?*Pixels = null, texture: c.struct_texture = .{} };
const Scene = struct {
    server: Server = .{},
    clients: [7]Client = @splat(.{}),
    buffers: [9]c.struct_rediwm_buffer = @splat(.{}),
    views: [9]c.struct_scene_view = @splat(.{}),
    draws: [9]c.struct_scene_draw = undefined,
    target: ?*c.struct_gpu_image = null,
    blurs: bool = false,
    target_hdr: bool = false,

    fn importImage(self: *Scene, format: u32, target: bool) ?*c.struct_gpu_image {
        const kind = below(4);
        const layout: c.struct_dma_layout = .{
            .width = 16,
            .height = 12,
            .format = format,
            .modifier = if (chance(12)) c.NATIVE_MOD_INVALID else @as(u64, kind) * 0x1_0000_0002,
            .planes = if (chance(12)) 1 + below(4) else kind + 1,
            .fd = .{ 2, 1, 0, 2 },
            .offset = .{ 0, 5, 6, 7 },
            .stride = .{ 64, 65, 66, 67 },
        };
        return c.gpu_import(self.server.graphics, &layout, target);
    }

    fn usable(self: *Scene) bool {
        return self.server.graphics != null and c.gpu_formats(self.server.graphics) != null;
    }

    fn replaceClient(self: *Scene, i: usize) void {
        const client = &self.clients[i];
        self.dropClient(i);
        const shared = i >= 4;
        const width: c_int = if (shared) 16 else @intCast(4 + below(5));
        const height: c_int = if (shared) 12 else @intCast(3 + below(4));
        client.image = c.pixman_image_create_bits(if (chance(2)) c.PIXMAN_a8r8g8b8 else c.PIXMAN_x8r8g8b8, width, height, null, 0);
        for (c.pixman_image_get_data(client.image)[0..@intCast(width * height)], 0..) |*pixel, at| pixel.* = @intCast(at * 7 + i * 0x01020304);
        if (!shared or !self.usable()) return;
        const formats = [_]u32{ c.DRM_FORMAT_XRGB8888, c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XBGR8888, c.DRM_FORMAT_XRGB2101010, c.DRM_FORMAT_NV12 };
        const imported = self.importImage(formats[below(formats.len)], false) orelse return;
        client.texture = .{ .buffer = @ptrCast(&word), .image = imported, .inverted = chance(2), .wait = if (chance(3)) @ptrCast(&word) else null };
        c.pixman_image_set_destroy_function(client.image, keep, &client.texture);
    }
    fn dropClient(self: *Scene, i: usize) void {
        const client = &self.clients[i];
        if (client.image) |image| _ = c.pixman_image_unref(image);
        c.gpu_drop(client.texture.image);
        client.* = .{};
    }
    fn keep(_: ?*Pixels, _: ?*anyopaque) callconv(.c) void {}

    fn arrange(self: *Scene) void {
        const count = below(self.draws.len + 1);
        // A frame borrows its clients, so replace them before arranging.
        for (0..self.clients.len) |i| if (self.clients[i].image == null or chance(12)) self.replaceClient(i);
        for (0..count) |i| {
            const view = &self.views[i];
            self.buffers[i].image = self.clients[below(self.clients.len)].image;
            view.buffer = &self.buffers[i];
            view.primary = below(2);
            view.item.width = @intCast(1 + below(30));
            view.item.height = @intCast(1 + below(30));
            view.item.content.opacity = @as(f32, @floatFromInt(1 + below(4))) / 4;
            view.item.content.transform = if (chance(400)) 9 else below(8);
            view.item.content.src_box = .{ .x = @floatFromInt(below(3)), .y = 0.5, .width = 3, .height = @floatFromInt(1 + below(3)) };
            self.draws[i] = .{
                .view = view,
                .head = below(2),
                .source = .{ .x = @floatFromInt(below(3)), .y = 1, .width = 7.5, .height = 6, .dest_width = 5, .dest_height = 6 },
                .target = .{ .x = @intCast(below(40)), .y = @intCast(below(20)), .width = @intCast(1 + below(20)), .height = 9 },
            };
            if (self.blurs and chance(3)) self.draws[i].backdrop = .{ .sigma = @floatFromInt(1 + below(9)), .saturation = 1.6, .radius = 3 };
        }
        self.server.draws = .{ .data = &self.draws, .size = count * @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(@TypeOf(self.draws)) };
        const width = c.pixman_image_get_width(self.server.output);
        const height = c.pixman_image_get_height(self.server.output);
        const x: i32 = @intCast(below(@intCast(width)));
        const y: i32 = @intCast(below(@intCast(height)));
        self.server.damage = if (chance(4)) full_frame(&self.server) else .{ .x = x, .y = y, .width = 1 + @as(i32, @intCast(below(@intCast(width - x)))), .height = 1 + @as(i32, @intCast(below(@intCast(height - y)))) };
    }

    fn step(self: *Scene) void {
        const server = &self.server;
        switch (below(12)) {
            0...4 => {
                self.arrange();
                const ok = c.vulkan_frame(server);
                log(.frame, .{ ok, server.damage.x, server.damage.y, server.damage.width, server.damage.height });
                if (!ok) log(.failed, .{});
                mixImage(server.output);
            },
            5...7 => {
                if (!self.usable()) return;
                if (self.target == null) {
                    self.target_hdr = chance(2);
                    self.target = self.importImage(if (self.target_hdr) c.DRM_FORMAT_XRGB2101010 else c.DRM_FORMAT_XRGB8888, true) orelse return;
                }
                self.arrange();
                if (self.target_hdr) log(.hdr, .{});
                log(.render, .{c.gpu_render(server, self.target, below(2), server.damage, if (self.target_hdr) 203 else 0)});
            },
            8 => {
                c.gpu_drop(self.target);
                self.target = null;
            },
            9 => {
                if (chance(4)) {
                    _ = c.pixman_image_unref(server.output);
                    server.output = newOutput();
                }
            },
            10 => self.replaceClient(below(self.clients.len)),
            else => if (self.clients[4 + below(3)].image) |image| {
                log(.materialize, .{c.gpu_materialize(image)});
                mixImage(image);
            },
        }
    }
};
fn newOutput() ?*Pixels {
    return c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, @intCast(20 + below(30)), @intCast(12 + below(20)), null, 0);
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;
fn nextDescriptor() c_int {
    const fd = std.c.dup(2);
    _ = std.c.close(fd);
    return fd;
}

fn configure() void {
    const nodes = [_]?[*:0]const u8{ null, null, null, null, "", "/dev/dri/renderD128", "/dev/dri/renderD129", "/missing" };
    const node = nodes[below(nodes.len)];
    _ = if (node) |path| setenv("REDIWM_RENDER_DRM_DEVICE", path, 1) else unsetenv("REDIWM_RENDER_DRM_DEVICE");
    trouble = ([_]u32{ 100, 2000, 20_000, 1_000_000_000 })[below(4)];
    physical_count = if (chance(30)) 0 else 1 + below(3);
    for (&physicals) |*physical| physical.* = .{
        .version = if (chance(8)) c.VK_API_VERSION_1_0 else c.VK_API_VERSION_1_1,
        .features = if (chance(8)) c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT else 0xffff,
        .families = 1 + below(3),
        .graphics = if (chance(8)) 9 else 0,
        .missing = if (chance(6)) below(extension_names.len) else 99,
        .render = !chance(10),
        .semaphores = if (chance(10)) below(3) else 3,
    };
    limits = std.mem.zeroes(c.VkPhysicalDeviceLimits);
    limits.maxImageDimension2D = if (chance(10)) 30 else 4096;
    limits.maxFramebufferWidth = if (chance(10)) 30 else 4096;
    limits.maxFramebufferHeight = 4096;
    limits.maxViewportDimensions = .{ 4096, if (chance(10)) 20 else 4096 };
    limits.minUniformBufferOffsetAlignment = if (chance(2)) 64 else 256;
    limits.maxMemoryAllocationCount = if (chance(10)) 8 else 4096;
    objects.clearRetainingCapacity();
    next_handle = 100;
    in_flight = false;
    wait_failed = false;
    staging_lost = false;
    staging_size = 0;
}

fn replay(blurs: bool) !void {
    defer objects.clearAndFree(std.testing.allocator);
    trace.reset();
    prng = .init(541);
    const descriptor = nextDescriptor();
    for (0..400) |session| {
        configure();
        var scene: Scene = .{ .blurs = blurs };
        const server = &scene.server;
        server.output = newOutput();
        for (server.heads[0..2], 0..) |*head, i| {
            head.index = @intCast(i);
            head.pixels = .{ .x = @intCast(i * 20), .y = @intCast(i * 3), .width = 16, .height = 12 };
        }
        server.graphics = c.vulkan_start(server);
        log(.session, .{ session, server.graphics != null, scene.usable() });
        const steps: usize = if (server.graphics == null) 1 else 300;
        for (0..steps) |_| if (!staging_lost) scene.step();
        for (0..scene.clients.len) |i| scene.dropClient(i);
        c.gpu_drop(scene.target);
        c.vulkan_finish(server.graphics);
        _ = c.pixman_image_unref(server.output);
        if (objects.count() != 0 or nextDescriptor() != descriptor) {
            std.debug.print("session {d}: {d} objects, descriptor {d}\n", .{ session, objects.count(), nextDescriptor() });
            return error.Leaked;
        }
    }
}

test "the Vulkan renderer drives its driver like the recording" {
    try replay(false);
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

// The driver fails at random here too: a blur that cannot be made leaves the
// frame without one, and leaves nothing behind.
test "blurs release everything when the driver fails" {
    try replay(true);
    try std.testing.expect(blur_draws > 1000);
}

test "polar preview records full rotated crop, border and isolated filtering in Vulkan descriptors" {
    objects = .empty;
    defer objects.deinit(std.testing.allocator);
    defer sector_probe = null;
    trace.reset();
    prng = .init(5491);
    for ([_]bool{ true, false }) |linear| {
        configure();
        _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
        trouble = 1_000_000_000;
        physical_count = 1;
        physicals[0] = .{
            .version = c.VK_API_VERSION_1_1,
            .features = if (linear) 0xffff else 0xffff & ~@as(u32, c.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT),
            .families = 1, .graphics = 0, .missing = 99, .render = false, .semaphores = 3,
        };
        sector_probe = .{};
        var server: Server = .{};
        server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 16, 16, null, 0).?;
        defer _ = c.pixman_image_unref(server.output);
        server.damage = full_frame(&server);
        server.graphics = c.vulkan_start(&server) orelse return error.NoDevice;
        {
            defer c.vulkan_finish(server.graphics);
            var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0).? };
            defer _ = c.pixman_image_unref(buffer.image);
            try expect(server.polar_ready.?(&server, buffer.image) == linear);
            var view: c.struct_scene_view = .{ .buffer = &buffer, .preview_layer = true };
            view.item.width = 16;
            view.item.height = 16;
            view.item.content.opacity = 0.75;
            view.item.content.filter_mode = c.REDIWM_FILTER_BILINEAR;
            view.item.content.transform = c.WL_OUTPUT_TRANSFORM_270;
            view.item.content.src_box = .{ .x = 1, .y = 2, .width = 6, .height = 4 };
            view.item.content.sector_rect = .{ 0.25, 0, 0.5, 1 };
            var draw: c.struct_scene_draw = .{
                .view = &view,
                .target = .{ .x = 4, .width = 8, .height = 16 },
                .source = .{ .x = 4, .width = 8, .height = 16, .dest_width = 8, .dest_height = 16 },
                .frame_clip = .{
                    .box = server.damage,
                    .sector = .{ .center = .{ 8, 8 }, .radii = .{ 2, 7 }, .axis = .{ 0, -1 }, .half_angle = .{ 0.8, 0.6 } },
                    .sector_height = 6, .sector_border = 2, .sector_color = .{ 0.5, 0, 0, 0.5 },
                },
            };
            server.draws = .{ .data = &draw, .size = @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(c.struct_scene_draw) };
            try expect(c.vulkan_frame(&server));
            const probe = &sector_probe.?;
            // Fake transfer bytes must reach the CPU atlas on both frames.
            // The original randomized driver trace uses no sector probe.
            const atlas = std.mem.sliceAsBytes(c.pixman_image_get_data(server.output)[0 .. 16 * 16]);
            for (atlas) |byte| try std.testing.expectEqual(@as(u8, 0x35), byte);
            if (linear) {
                try expect(probe.writes == 1 and probe.linear != 0 and probe.bound == probe.linear);
                const block = probe.block;
                try expect(block.npoly == -1 and block.alpha == 0.75 and block.border == 2);
                try std.testing.expectEqualDeep(draw.frame_clip.sector_color, block.bcolor);
                try std.testing.expectEqualDeep([2]f32{ 6, 1 }, block.sector_map);
                try std.testing.expectEqualDeep(view.item.content.sector_rect, block.sector_rect);
                try std.testing.expectEqualDeep([8]f32{ 0.875, 0.25, 0.875, 0.75, 0.125, 0.25, 0.125, 0.75 }, @as([8]f32, @bitCast(block.sector_coords)));
            } else try expect(probe.writes == 0 and probe.linear == 0);
            draw.frame_clip = .{};
            view.preview_layer = false;
            probe.readback_byte = 0xca;
            try expect(c.vulkan_frame(&server));
            for (atlas) |byte| try std.testing.expectEqual(@as(u8, 0xca), byte);
            try expect(probe.writes == @as(usize, @intFromBool(linear)) + 1);
            try expect(probe.bound != 0 and probe.bound != probe.linear);
            try expect(probe.block.border == 0 and probe.block.sector_map[0] == 0);

            // A projected 5-unit radius at 125% must survive the descriptor
            // write without rounding or retaining the previous sector.
            draw.frame_clip = .{
                .box = .{ .x = -2, .y = 1, .width = 18, .height = 15 },
                .radius = 6.25,
            };
            try expect(c.vulkan_frame(&server));
            try expect(probe.block.use_shape == 1 and probe.block.npoly == 0);
            try expect(probe.block.origin[0] == -2 and probe.block.origin[1] == 1);
            try expect(probe.block.size[0] == 18 and probe.block.size[1] == 15);
            for (probe.block.radii) |radius| try expect(radius == 6.25);
            draw.frame_clip = .{};
            try expect(c.vulkan_frame(&server));
            try expect(probe.block.use_shape == 0);
            try expect(probe.writes == @as(usize, @intFromBool(linear)) + 3);

            // Same upload, different descriptors: 125% client, exact copy,
            // then scaled shell artwork. Unsupported formats stay nearest.
            const nearest = probe.bound;
            var surface: c.struct_surface = .{};
            view.surface = &surface;
            view.item.content.transform = c.WL_OUTPUT_TRANSFORM_NORMAL;
            view.item.content.src_box = .{ .width = 8, .height = 8 };
            draw.source = .{ .width = 16, .height = 16, .dest_width = 16, .dest_height = 16 };
            draw.target = .{ .width = 10, .height = 10 };
            try expect(c.vulkan_frame(&server));
            try expect(probe.bound == (if (linear) probe.linear else nearest));
            if (!linear) try expect(probe.linear == 0);
            draw.target = .{ .width = 8, .height = 8 };
            try expect(c.vulkan_frame(&server));
            try expect(probe.bound == nearest);
            view.surface = null;
            draw.target = .{ .width = 10, .height = 10 };
            try expect(c.vulkan_frame(&server));
            try expect(probe.bound == nearest);
            try expect(probe.writes == @as(usize, @intFromBool(linear)) + 6);
        }
        try expect(objects.count() == 0);
    }
}

fn allowMove(_: [*c]Server) callconv(.c) bool {
    return true;
}

extern fn replay_move_strip(server: *Server, id: u64, mesh: *const c.struct_rediwm_ribbon, box: Box) bool;
extern fn replay_popup_strip(server: *Server, mesh: *const c.struct_rediwm_ribbon, box: Box) bool;
var strip_probe: ?struct {
    vertex_offset: u64 = 0,
    check_owner: bool = false,
    uploads: usize = 0,
    quad_count: usize = 0,
    before: usize = 0,
    clip: c.VkRect2D = .{},
    controls_view: usize = 0,
    strip_view: usize = 0,
    shaped: usize = 0,
    pipelines: usize = 0,
    writes: usize = 0,
    draws: usize = 0,
    params: c.struct_ribbon_uniforms = .{},
    scissor: c.VkRect2D = .{},
    vertices: [6][4]f32 = @splat(@splat(0)),
} = null;

test "procedural popup strip inherits damage, uploads once per frame and leaves the next quad alone" {
    objects = .empty;
    defer objects.deinit(std.testing.allocator);
    defer strip_probe = null;
    trace.reset();
    prng = .init(5491);
    {
        configure();
        _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
        trouble = 1_000_000_000;
        physical_count = 1;
        physicals[0] = .{
            .version = c.VK_API_VERSION_1_1,
            .features = 0xffff,
            .families = 1, .graphics = 0, .missing = 99, .render = false, .semaphores = 3,
        };
        strip_probe = .{};
        var server: Server = .{};
        server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 16, 16, null, 0).?;
        defer _ = c.pixman_image_unref(server.output);
        server.damage = full_frame(&server);
        server.graphics = c.vulkan_start(&server) orelse return error.NoDevice;
        {
            defer c.vulkan_finish(server.graphics);
            var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0).? };
            defer _ = c.pixman_image_unref(buffer.image);
            var view: c.struct_scene_view = .{ .buffer = &buffer };
            view.item.width = 16;
            view.item.height = 16;
            view.item.content.opacity = 1;
            var draw: c.struct_scene_draw = .{
                .view = &view, .target = server.damage,
                .source = .{ .width = 16, .height = 16, .dest_width = 16, .dest_height = 16 },
            };
            server.draws = .{ .data = &draw, .size = @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(c.struct_scene_draw) };
            server.damage = .{ .x = 4, .y = 5, .width = 6, .height = 3 };
            const box: Box = .{ .x = 2, .y = 3, .width = 12, .height = 10 };
            var mesh: c.struct_rediwm_ribbon = .{
                .edge = 5, .count = 6, .color = .{ 1, 0, 0, 0.1 }, .core_color = .{ 0, 1, 0, 0.5 }, .fade = .{ 0.75, 0 },
            };
            for (0..3) |row| {
                const v = @as(f32, @floatFromInt(row)) / 2;
                mesh.vertices[row * 2] = .{ 0, v, 0, 12 + v };
                mesh.vertices[row * 2 + 1] = .{ 1, v, 1, 12 + v };
            }
            const probe = &strip_probe.?;
            try expect(replay_popup_strip(&server, &mesh, box));
            try expect(probe.scissor.offset.x == 4 and probe.scissor.offset.y == 5);
            try expect(probe.scissor.extent.width == 6 and probe.scissor.extent.height == 3);
            try expect(probe.params.mode == 5 and probe.params.bcolor[3] == 0.5);
            try std.testing.expectEqualDeep([4]f32{ 2, 3, 12, 10 }, probe.params.dst);
            try std.testing.expectEqualDeep([4]f32{ 12, 5, 1, 12.5 }, probe.vertices[3]);
            mesh.fade[1] = 0.25;
            try expect(replay_popup_strip(&server, &mesh, box));
            try expect(probe.params.fade[1] == 0.25);
            try expect(probe.vertex_offset != 0);
            mesh.vertices[0][3] = 11;
            try expect(!replay_popup_strip(&server, &mesh, box));
            mesh.vertices[0][3] = 12;
            mesh.count = 257;
            try expect(!replay_popup_strip(&server, &mesh, box));
            mesh.count = 6;
            mesh.edge = 2;
            try expect(!replay_popup_strip(&server, &mesh, box));
            try expect(c.vulkan_frame(&server));
            try expect(probe.vertex_offset == 0);
            try expect(probe.pipelines == 1 and probe.writes == 2 and probe.draws == 2);

            // Standalone SDR perimeter after one ordinary quad. Exercise
            // the ribbon ABI separately from the rounded Classic producer.
            probe.* = .{};
            var ring: c.struct_rediwm_ribbon = .{
                .edge = 1, .count = 10, .color = mesh.color, .core_color = mesh.core_color,
            };
            const corners = [_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 } };
            for (corners, 0..) |p, i| {
                ring.vertices[2 * i] = .{ 0.25 + p[0] / 2, 0.25 + p[1] / 2, 0, 1 };
                ring.vertices[2 * i + 1] = .{ p[0], p[1], 1, 1 };
            }
            ring.vertices[9][0] = 1;
            try expect(!replay_popup_strip(&server, &ring, box));
            ring.vertices[9][0] = 0;
            const shifted: Box = .{ .x = 6, .y = 3, .width = 12, .height = 10 };
            try expect(replay_popup_strip(&server, &ring, shifted));
            try expect(probe.params.mode == 1 and probe.draws == 1 and probe.before == 1);
            try expect(probe.clip.offset.x == 6 and probe.clip.extent.width == 4);
            try expect(probe.clip.offset.y == 5 and probe.clip.extent.height == 3);
            const initial_uploads = probe.uploads;
            for (ring.vertices[0..ring.count]) |*v| v[3] = 0.25;
            try expect(replay_popup_strip(&server, &ring, shifted));
            try std.testing.expectEqualDeep([4]f32{ 3, 2.5, 0, 0.25 }, probe.vertices[0]);
            try expect(probe.uploads == initial_uploads and probe.draws == 2);
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and probe.vertex_offset == 0);

            // Installed route, with a background, blur, 8x8 selector at
            // 125% and a later ordinary leaf. Keep the tail replay above.
            probe.* = .{ .check_owner = true };
            c.wl_list_init(&server.captures);
            server.head_count = 1;
            server.heads[0].pixels = full_frame(&server);
            server.damage = full_frame(&server);
            var owner = view;
            owner.box = .{ .width = 8, .height = 8 };
            owner.item.width = 8;
            owner.item.height = 8;
            const controls = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0).?;
            defer _ = c.pixman_image_unref(controls);
            mesh.edge = 5;
            var layer: c.struct_workspace_smoke = .{ .owner = &owner, .controls = controls, .mesh = mesh };
            server.workspace_smoke = &layer;
            defer server.workspace_smoke = null;
            var stack = [_]c.struct_scene_draw{ draw, .{
                .view = &owner,
                .target = .{ .x = 2, .y = 3, .width = 10, .height = 10 },
                .source = .{ .width = 8, .height = 8, .dest_width = 8, .dest_height = 8 },
                .backdrop = .{ .sigma = 1, .saturation = 1 },
            }, draw };
            server.draws = .{ .data = &stack, .size = @sizeOf(@TypeOf(stack)), .alloc = @sizeOf(@TypeOf(stack)) };
            try expect(c.vulkan_frame(&server));
            // Background + both blur axes + backdrop, strip, controls + later quad.
            try expect(probe.draws == 1 and probe.before == 4 and probe.quad_count == 6);
            try expect(probe.controls_view != 0 and probe.controls_view == probe.strip_view);
            try expect(probe.clip.offset.x == 2 and probe.clip.offset.y == 3);
            try expect(probe.clip.extent.width == 10 and probe.clip.extent.height == 10);
            try expect(probe.scissor.extent.width == 16 and probe.vertex_offset == 0);
            try std.testing.expectEqualDeep([4]f32{ 10, 5, 1, 12.5 }, probe.vertices[3]);
            const uploads = probe.uploads;
            const controls_view = probe.strip_view;
            try expect(server.smoke_submitted);
            server.smoke_submitted = false;
            layer.mesh.fade[1] = 0.5;
            stack[1].backdrop = .{};
            server.damage = .{ .x = 7, .y = 8, .width = 8, .height = 8 };
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and probe.clip.offset.x == 7 and probe.clip.extent.width == 5);
            try expect(server.smoke_submitted and probe.params.fade[1] == 0.5);
            try expect(probe.uploads == uploads and probe.strip_view == controls_view);
            server.smoke_submitted = false;
            server.capture_suspended = true;
            try expect(c.vulkan_frame(&server));
            server.capture_suspended = false;
            server.guard_view = &owner;
            try expect(c.vulkan_frame(&server));
            server.guard_view = null;
            server.heads[0].hdr_white = 100;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and !server.smoke_submitted);
            // Volume: a logical 8x8 popup owns a full 10x10 source at
            // 125%. Never stretch the old logical controls to fit.
            server.heads[0].hdr_white = 0;
            server.damage = full_frame(&server);
            const physical = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 10, 10, null, 0).?;
            defer _ = c.pixman_image_unref(physical);
            var full = buffer;
            full.image = physical;
            owner.buffer = &full;
            owner.physical_raster = true;
            owner.item.content.src_box = .{ .width = 10, .height = 10 };
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and !server.smoke_submitted);
            const crisp = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 10, 10, null, 0).?;
            defer _ = c.pixman_image_unref(crisp);
            layer.controls = crisp;
            probe.* = .{ .check_owner = true };
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 1 and probe.before == 1 and server.smoke_submitted);
            try expect(probe.strip_view != 0 and probe.strip_view == probe.controls_view);
            const physical_uploads = probe.uploads;
            layer.mesh.fade[1] = 0.75;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and probe.uploads == physical_uploads);
            server.smoke_submitted = false;
            stack[1].target.width = 9;
            try expect(c.vulkan_frame(&server));
            stack[1].target.width = 10;
            owner.item.content.src_box.width = 9;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and !server.smoke_submitted);
            owner.item.content.src_box.width = 10;
            // Retire the borrowed layer and return to ordinary SDR composition.
            server.workspace_smoke = null;
            server.heads[0].hdr_white = 0;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 2 and !server.smoke_submitted);

            // Background, below-parent child, moving root, blurred occluder,
            // later leaf. Resolve anew, including after the client is culled.
            var moving: c.struct_surface = .{ .map_id = 71, .visual = view };
            moving.root = &moving;
            moving.visual.surface = &moving;
            var child: c.struct_surface = .{ .root = &moving, .visual = view };
            child.visual.surface = &child;
            var group = [_]c.struct_scene_draw{ draw, draw, draw, stack[1], draw };
            group[1].view = &child.visual;
            group[2].view = &moving.visual;
            group[3].backdrop = .{ .sigma = 1, .saturation = 1 };
            server.draws = .{ .data = &group, .size = @sizeOf(@TypeOf(group)), .alloc = @sizeOf(@TypeOf(group)) };
            server.damage = full_frame(&server);
            probe.* = .{ .check_owner = true };
            try expect(replay_move_strip(&server, 71, &ring, box));
            try expect(probe.draws == 1 and probe.before == 1 and probe.quad_count == 8);
            try expect(probe.strip_view != 0 and probe.strip_view != probe.controls_view);
            try expect(!server.smoke_submitted and probe.vertex_offset == 0);
            const dummy = probe.strip_view;
            group[3].backdrop = .{};
            group[1].target.x = 6;
            group[2].target.x = 6;
            server.damage = .{ .x = 2, .y = 4, .width = 2, .height = 3 };
            probe.* = .{ .check_owner = true };
            try expect(replay_move_strip(&server, 71, &ring, box));
            try expect(probe.draws == 1 and probe.before == 1 and probe.quad_count == 3);
            try expect(probe.strip_view == dummy and probe.clip.extent.width == 2);
            moving.map_id = 72;
            try expect(!replay_move_strip(&server, 71, &ring, box));
            server.workspace_smoke = &layer;
            try expect(!replay_move_strip(&server, 72, &ring, box));
            server.workspace_smoke = null;
            server.capture_suspended = true;
            try expect(!replay_move_strip(&server, 72, &ring, box));
            server.capture_suspended = false;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 1 and probe.vertex_offset == 0);

            // Installed draw path. A frame leaf without a surface precedes
            // both the below-parent child and root. No client upload owns it.
            var tree: c.struct_rediwm_tree = .{};
            tree.node.enabled = true;
            tree.node.data = &moving;
            moving.tree = &tree;
            var client_buffer = buffer;
            client_buffer.node.parent = &tree;
            moving.visual.buffer = &client_buffer;
            child.visual.buffer = &client_buffer;
            var rim = view;
            rim.buffer = &client_buffer;
            var decorated = [_]c.struct_scene_draw{ draw, draw, group[1], group[2], group[3], draw };
            decorated[1].view = &rim;
            decorated[4].backdrop = .{ .sigma = 1, .saturation = 1 };
            server.draws = .{ .data = &decorated, .size = @sizeOf(@TypeOf(decorated)), .alloc = @sizeOf(@TypeOf(decorated)) };
            server.damage = full_frame(&server);
            var live: c.struct_move_perimeter = .{ .map_id = 72, .mesh = ring, .box = box };
            server.move_ready = allowMove;
            server.move_perimeter = &live;
            probe.* = .{ .check_owner = true };
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 1 and probe.before == 1 and probe.quad_count == 9);
            try expect(probe.strip_view == dummy and probe.vertex_offset == 0 and !server.smoke_submitted);
            // Interleaved group, stale instance, then lost KMS eligibility.
            decorated[2] = draw;
            try expect(c.vulkan_frame(&server));
            decorated[2] = group[1];
            tree.node.x = 3;
            try expect(c.vulkan_frame(&server));
            tree.node.x = 0;
            moving.map_id = 73;
            try expect(c.vulkan_frame(&server));
            server.move_ready = null;
            live.map_id = 73;
            try expect(c.vulkan_frame(&server));
            try expect(probe.draws == 1);
            server.move_perimeter = null;
        }
        try expect(objects.count() == 0);
    }
}
