// RediWM's Vulkan pass runs on the compositor thread with either a device
// borrowed from wlroots or the device of our own wlr_renderer.
#include "owned.h"
#include "../scene_dmabuf.h"

bool vk_ok(struct vk_device *device, VkResult result, const char *operation) {
    if (result == VK_SUCCESS) return true;
    if (result == VK_ERROR_DEVICE_LOST && !device->lost) {
        device->lost = true;
        wl_signal_emit_mutable(&device->renderer->events.lost, NULL);
    }
    wlr_log(WLR_ERROR, "scene pass: %s: Vulkan error %d", operation, result);
    return false;
}

uint32_t vk_memory_type(struct vk_device *device, uint32_t bits, VkMemoryPropertyFlags flags) {
    for (uint32_t i = 0; i < device->memory.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (device->memory.memoryTypes[i].propertyFlags & flags) == flags) return i;
    return UINT32_MAX;
}

static void device_destroy(struct vk_device *device) {
    if (!device) return;
    if (!wl_list_empty(&device->pending)) vkDeviceWaitIdle(device->dev);
    struct vk_frame *frame, *next;
    wl_list_for_each_safe(frame, next, &device->pending, link) vk_frame_destroy(frame);
    vk_imports_finish(&device->targets);
    if (device->upload_target) wlr_buffer_drop(device->upload_target);
    wlr_color_transform_unref(device->identity);
    vk_image_unref(device->dummy);
    struct vk_commands *commands, *next_commands;
    wl_list_for_each_safe(commands, next_commands, &device->spare_commands, link)
        vk_commands_destroy(device, commands);
    vk_cache_close(device);
    vk_pipelines_finish(device);
    struct vk_chunk *chunk, *next_chunk;
    wl_list_for_each_safe(chunk, next_chunk, &device->spare_chunks, link) vk_chunk_destroy(device, chunk);
    vkDestroySampler(device->dev, device->nearest, NULL);
    vkDestroySampler(device->dev, device->linear, NULL);
    vkDestroyDescriptorSetLayout(device->dev, device->uniforms, NULL);
    vkDestroyPipelineCache(device->dev, device->cache, NULL);
    if (device->owned) {
        // The renderer and its textures can outlive a scene. Leave its queue
        // available to read_pixels and allow a fresh pass to attach later.
        device->owned->scene = NULL;
        device->loop = NULL;
        device->allocator = NULL;
        device->dummy = NULL;
        device->upload_target = NULL;
        device->nearest = device->linear = VK_NULL_HANDLE;
        device->uniforms = VK_NULL_HANDLE;
        device->cache = VK_NULL_HANDLE;
        device->spare_command_count = device->spare_chunk_count = 0;
    } else free(device);
}

// wlroots can fall back to blocking when SYNC_FD is unavailable. Our
// independent submissions require both directions even with the extension.
bool vk_init_interop(struct vk_device *device) {
    device->fd_properties =
        (PFN_vkGetMemoryFdPropertiesKHR)vkGetDeviceProcAddr(device->dev, "vkGetMemoryFdPropertiesKHR");
    device->import_sync = (PFN_vkImportSemaphoreFdKHR)vkGetDeviceProcAddr(device->dev, "vkImportSemaphoreFdKHR");
    device->export_sync = (PFN_vkGetSemaphoreFdKHR)vkGetDeviceProcAddr(device->dev, "vkGetSemaphoreFdKHR");
    if (!device->fd_properties || !device->import_sync || !device->export_sync) return false;
    const VkPhysicalDeviceExternalSemaphoreInfo info = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO,
        .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT};
    VkExternalSemaphoreProperties props = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES};
    vkGetPhysicalDeviceExternalSemaphoreProperties(device->physical, &info, &props);
    const VkExternalSemaphoreFeatureFlags required = VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT |
                                                      VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT;
    return (props.externalSemaphoreFeatures & required) == required;
}

static bool matches(struct wlr_renderer *renderer) {
    return vk_owner(renderer) || wlr_renderer_is_vk(renderer);
}

static bool has_alpha(struct wlr_texture *texture) {
    struct owned_vk_texture *owned = vk_owned_texture(texture);
    return owned ? owned->pixels->alpha : wlr_vk_texture_has_alpha(texture);
}

static struct vk_device *device_create(struct rediwm_scene_renderer *scene, struct wlr_allocator *allocator,
                                       struct wl_event_loop *loop) {
    struct wlr_renderer *renderer = scene->renderer;
    if (!allocator || !loop || !matches(renderer)) return NULL;
    struct owned_vk *owner = vk_owner(renderer);
    if (owner && (owner->scene || owner->gpu.lost)) return NULL;
    struct vk_device *device = owner ? &owner->gpu : calloc(1, sizeof(*device));
    if (!device) return NULL;
    device->allocator = allocator;
    device->loop = loop;
    if (!owner) {
        device->renderer = renderer;
        device->physical = wlr_vk_renderer_get_physical_device(renderer);
        device->dev = wlr_vk_renderer_get_device(renderer);
        device->family = wlr_vk_renderer_get_queue_family(renderer);
        vkGetDeviceQueue(device->dev, device->family, 0, &device->queue);
        vkGetPhysicalDeviceMemoryProperties(device->physical, &device->memory);
    }
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(device->physical, &props);
    device->ubo_alignment = props.limits.minUniformBufferOffsetAlignment;
    const VkPhysicalDeviceLimits *limits = &props.limits;
    device->max_target_extent = (VkExtent2D){
        limits->maxFramebufferWidth < limits->maxViewportDimensions[0] ? limits->maxFramebufferWidth : limits->maxViewportDimensions[0],
        limits->maxFramebufferHeight < limits->maxViewportDimensions[1] ? limits->maxFramebufferHeight : limits->maxViewportDimensions[1],
    };
    device->cache_dir = -1;
    wl_list_init(&device->spare_commands);
    wl_list_init(&device->spare_chunks);
    wl_list_init(&device->pending);
    wl_signal_init(&device->frame_available);
    wl_list_init(&device->targets);
    wl_list_init(&device->formats);
    wl_list_init(&device->layouts);
    wl_list_init(&device->pipelines);
    if (!owner) {
        if (!vk_init_interop(device)) goto fail;
        device->identity = wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_EXT_LINEAR);
        if (!device->identity) goto fail;
    }
    device->upload_target = vk_allocate_buffer(device, DRM_FORMAT_ARGB8888, 1, 1);
    if (!scene_dmabuf_exchange_supported(device->upload_target)) goto fail;
    if (!vk_cache_open(device, &props)) goto fail;
    for (unsigned i = 0; i < 2; i++) {
        const VkFilter filter = i ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
        if (!vk_ok(device,
                   vkCreateSampler(device->dev,
                                   &(VkSamplerCreateInfo){.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                                                          .minFilter = filter,
                                                          .magFilter = filter,
                                                          .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                                                          .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                                                          .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE},
                                   NULL, i ? &device->linear : &device->nearest),
                   "create sampler"))
            goto fail;
    }
    const VkDescriptorSetLayoutBinding uniforms = {0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 1,
                                                   VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, NULL};
    if (!vk_ok(device,
               vkCreateDescriptorSetLayout(
                   device->dev,
                   &(VkDescriptorSetLayoutCreateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                                      .bindingCount = 1,
                                                      .pBindings = &uniforms},
                   NULL, &device->uniforms),
               "create uniform layout"))
        goto fail;
    device->dummy = vk_make_image(device, VK_FORMAT_R8G8B8A8_UNORM, 1, 1, NULL);
    if (!device->dummy || !vk_output_image(device, device->upload_target)) goto fail;
    // Fail during selection if a mandatory shaped pipeline cannot be built.
    struct vk_layout *layout = vk_layout(device, VK_FORMAT_UNDEFINED, 0, 0, false);
    if (!layout || !vk_pipeline(device, vk_output_image(device, device->upload_target)->format, layout,
                                &(struct program){.family = SHADER_SHAPED}, true))
        goto fail;
    if (owner) {
        // Only the wlroots renderer needs a scratch pass to flush its uploads.
        wlr_buffer_drop(device->upload_target);
        device->upload_target = NULL;
        owner->scene = scene;
    }
    return device;
fail:
    device_destroy(device);
    return NULL;
}

static bool fp16_supported(struct vk_device *device) {
    VkFormatProperties props;
    vkGetPhysicalDeviceFormatProperties(device->physical, VK_FORMAT_R16G16B16A16_SFLOAT, &props);
    const VkFormatFeatureFlags required = VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT |
                                          VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
                                          VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
    return (props.optimalTilingFeatures & required) == required;
}

// Settings may be opened after workers have started. Probe the actual render
// node directly, without changing WLR_RENDERER or creating an output pass.
static bool probe_device(int fd, struct wlr_allocator *allocator) {
    if (fd < 0) return false;
    struct wlr_renderer *renderer = wlr_vk_renderer_create_with_drm_fd(fd);
    if (!renderer) return false;
    struct vk_device candidate = {.renderer = renderer,
                                  .allocator = allocator,
                                  .dev = wlr_vk_renderer_get_device(renderer),
                                  .physical = wlr_vk_renderer_get_physical_device(renderer)};
    bool available = vk_init_interop(&candidate);
    if (available) {
        struct wlr_buffer *buffer = vk_allocate_buffer(&candidate, DRM_FORMAT_ARGB8888, 1, 1);
        available = scene_dmabuf_exchange_supported(buffer);
        if (buffer) wlr_buffer_drop(buffer);
    }
    wlr_renderer_destroy(renderer);
    return available;
}

static void reset_samples(struct vk_frame *frame) { memset(frame->bindings, 0, sizeof(frame->bindings)); }

const struct scene_vk_backend scene_vk = {
    .automatic_candidate = vk_has_automatic_candidate,
    .policy = vk_driver_policy,
    .probe = probe_device,
    .matches = matches,
    .create = device_create,
    .destroy = device_destroy,
    .uploaded = vk_buffer_uploaded,
    .allocate = vk_allocate_buffer,
    .linear = fp16_supported,
    .size = vk_target_size,
    .release = vk_image_unref,
    .busy = vk_frame_busy,
    .begin = vk_frame_begin,
    .submit = vk_frame_submit,
    .target = vk_target,
    .clear = vk_clear,
    .reset_samples = reset_samples,
    .sample = vk_sample_target,
    .texture = vk_sample_texture,
    .supports_front = vk_front_supported,
    .has_alpha = has_alpha,
    .draw = vk_draw,
};
