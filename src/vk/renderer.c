// Vulkan instance, exact DRM device selection and wlroots renderer callbacks.
// No WSI surface or VkSwapchainKHR: the output backend owns presentation.
#define _POSIX_C_SOURCE 200809L
#include "owned.h"
#include <sys/stat.h>
#ifdef __linux__
#include <sys/sysmacros.h>
#endif
#include <xf86drm.h>

static const struct wlr_renderer_impl renderer_impl;

struct owned_vk *vk_owner(struct wlr_renderer *base) {
    if (base->private.impl != &renderer_impl) return NULL;
    struct owned_vk *owner = wl_container_of(base, owner, base);
    return owner;
}

bool rediwm_renderer_is_owned_vulkan(struct wlr_renderer *renderer) {
    return vk_owner(renderer) != NULL;
}

struct wlr_allocator *rediwm_owned_vulkan_allocator(struct wlr_renderer *renderer) {
    struct owned_vk *owner = vk_owner(renderer);
    return owner ? owned_device_allocator(owner->display) : NULL;
}

static const struct wlr_drm_format_set *texture_formats(struct wlr_renderer *renderer, uint32_t caps) {
    struct owned_vk *owner = vk_owner(renderer);
    if (caps & WLR_BUFFER_CAP_DMABUF) return &owner->sample;
    return caps & WLR_BUFFER_CAP_DATA_PTR ? &owner->shm : NULL;
}

static const struct wlr_drm_format_set *render_formats(struct wlr_renderer *renderer) {
    return &vk_owner(renderer)->display->render;
}

static int drm_fd(struct wlr_renderer *renderer) {
    return vk_owner(renderer)->display->fd;
}

static struct wlr_render_pass *begin_pass(struct wlr_renderer *renderer,
        struct wlr_buffer *target, const struct wlr_buffer_pass_options *options) {
    struct rediwm_scene_renderer *scene = vk_owner(renderer)->scene;
    return scene ? rediwm_scene_pass_begin(scene, target, options) : NULL;
}

static void destroy(struct wlr_renderer *renderer) {
    struct owned_vk *owner = vk_owner(renderer);
    assert(!owner->scene);
    if (owner->display) owner->display->exporter = NULL;
    vk_owned_textures_finish(owner);
    wlr_drm_format_set_finish(&owner->video_copy);
    wlr_drm_format_set_finish(&owner->exportable);
    wlr_drm_format_set_finish(&owner->sample);
    wlr_drm_format_set_finish(&owner->shm);
    if (owner->gpu.dev) vkDestroyDevice(owner->gpu.dev, NULL);
    if (owner->instance) vkDestroyInstance(owner->instance, NULL);
    owned_device_unref(owner->display);
    free(owner);
}

static const struct wlr_renderer_impl renderer_impl = {
    .get_texture_formats = texture_formats,
    .get_render_formats = render_formats,
    .get_drm_fd = drm_fd,
    .texture_from_buffer = vk_texture_from_buffer,
    .begin_buffer_pass = begin_pass,
    .destroy = destroy,
};

static const char *const extensions[] = {
    VK_EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME,
    VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
    VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME,
    VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
    VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
    VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
};
enum { extension_count = sizeof(extensions) / sizeof(extensions[0]) };

static bool supports_extensions(VkPhysicalDevice physical) {
    uint32_t count;
    if (vkEnumerateDeviceExtensionProperties(physical, NULL, &count, NULL) != VK_SUCCESS || !count) return false;
    VkExtensionProperties *available = calloc(count, sizeof(*available));
    if (!available) return false;
    bool ok = vkEnumerateDeviceExtensionProperties(physical, NULL, &count, available) == VK_SUCCESS;
    for (unsigned i = 0; ok && i < extension_count; i++) {
        ok = false;
        for (unsigned j = 0; j < count; j++) {
            if (strcmp(available[j].extensionName, extensions[i]) == 0) {
                ok = true;
                break;
            }
        }
    }
    free(available);
    return ok;
}

static bool select_gpu(struct owned_vk *owner) {
    struct stat selected;
    if (fstat(owner->display->fd, &selected) < 0) return false;
    uint32_t count;
    if (vkEnumeratePhysicalDevices(owner->instance, &count, NULL) != VK_SUCCESS || !count) return false;
    VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
    if (!devices) return false;
    if (vkEnumeratePhysicalDevices(owner->instance, &count, devices) == VK_SUCCESS) {
        for (uint32_t i = 0; i < count; i++) {
            if (!supports_extensions(devices[i])) continue;
            VkPhysicalDeviceDrmPropertiesEXT drm = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT};
            VkPhysicalDeviceProperties2 props = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm};
            vkGetPhysicalDeviceProperties2(devices[i], &props);
            if (!drm.hasRender || drm.renderMajor != major(selected.st_rdev) ||
                    drm.renderMinor != minor(selected.st_rdev) || props.properties.apiVersion < VK_API_VERSION_1_2)
                continue;
            owner->gpu.physical = devices[i];
            const VkPhysicalDeviceLimits *limits = &props.properties.limits;
            uint32_t max = limits->maxImageDimension2D;
            if (max > limits->maxFramebufferWidth) max = limits->maxFramebufferWidth;
            if (max > limits->maxFramebufferHeight) max = limits->maxFramebufferHeight;
            owner->display->max_size = max > INT32_MAX ? INT32_MAX : (int)max;
            break;
        }
    }
    free(devices);
    if (!owner->gpu.physical)
        wlr_log(WLR_ERROR, "No Vulkan 1.2 GPU with DMA-BUF and sync-file support matches render node %u:%u",
            major(selected.st_rdev), minor(selected.st_rdev));
    return owner->gpu.physical != VK_NULL_HANDLE;
}

static bool open_gpu(struct owned_vk *owner) {
    struct vk_device *gpu = &owner->gpu;
    gpu->renderer = &owner->base;
    gpu->owned = owner;
    wl_list_init(&gpu->spare_commands);
    const VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "RediWM", .apiVersion = VK_API_VERSION_1_2};
    const VkInstanceCreateInfo instance = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    if (!vk_ok(gpu, vkCreateInstance(&instance, NULL, &owner->instance), "create instance") ||
            !select_gpu(owner)) return false;

    uint32_t count;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu->physical, &count, NULL);
    VkQueueFamilyProperties *families = calloc(count, sizeof(*families));
    if (!families) return false;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu->physical, &count, families);
    uint32_t family = 0;
    while (family < count && !(families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT)) family++;
    free(families);
    if (family == count) return false;
    gpu->family = family;

    VkPhysicalDeviceSamplerYcbcrConversionFeatures ycbcr = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES};
    VkPhysicalDeviceFeatures2 features = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &ycbcr};
    vkGetPhysicalDeviceFeatures2(gpu->physical, &features);
    owner->ycbcr = ycbcr.samplerYcbcrConversion;
    const float priority = 1.f;
    const VkDeviceQueueCreateInfo queue = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &priority};
    const VkDeviceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &ycbcr,
        .pQueueCreateInfos = &queue, .queueCreateInfoCount = 1,
        .enabledExtensionCount = extension_count, .ppEnabledExtensionNames = extensions};
    if (!vk_ok(gpu, vkCreateDevice(gpu->physical, &info, NULL, &gpu->dev), "create logical device")) return false;
    vkGetDeviceQueue(gpu->dev, family, 0, &gpu->queue);
    vkGetPhysicalDeviceMemoryProperties(gpu->physical, &gpu->memory);
    owner->get_fd = (PFN_vkGetMemoryFdKHR)vkGetDeviceProcAddr(gpu->dev, "vkGetMemoryFdKHR");
    owner->get_modifier = (PFN_vkGetImageDrmFormatModifierPropertiesEXT)
        vkGetDeviceProcAddr(gpu->dev, "vkGetImageDrmFormatModifierPropertiesEXT");
    return owner->get_fd && owner->get_modifier && vk_init_interop(gpu);
}

struct wlr_renderer *rediwm_owned_vulkan_create(struct wlr_backend *backend) {
    if (!(backend->buffer_caps & WLR_BUFFER_CAP_DMABUF)) return NULL;
    struct owned_vk *owner = calloc(1, sizeof(*owner));
    if (!owner) return NULL;
    wlr_renderer_init(&owner->base, &renderer_impl, WLR_BUFFER_CAP_DMABUF);
    wl_list_init(&owner->textures);
    wl_list_init(&owner->imports);
    owner->display = owned_device_create(backend);
    if (!owner->display || !open_gpu(owner) || !vk_init_formats(owner)) {
        destroy(&owner->base);
        return NULL;
    }
    owner->display->exporter = &owner->base;
    owner->display->export_dmabuf = vk_export_dmabuf;
    uint64_t cap;
    owner->base.features.timeline = drmGetCap(owner->display->fd, DRM_CAP_SYNCOBJ_TIMELINE, &cap) == 0 && cap;
    wlr_log(WLR_INFO, "RediWM Vulkan: %zu texture formats, %zu render formats, timelines %s",
        owner->sample.len, owner->display->render.len, owner->base.features.timeline ? "on" : "off");
    return &owner->base;
}
