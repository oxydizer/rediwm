#define _POSIX_C_SOURCE 200809L
// RGB render attachments, including wlroots swapchain dma-bufs. Client textures
// use wlroots' public VkImage accessor and have independent frame ownership.
#include "internal.h"
#include <fcntl.h>
#include <sys/stat.h>

static VkFormat drm_format(uint32_t fourcc) {
    switch (fourcc) {
    case DRM_FORMAT_XRGB8888:
    case DRM_FORMAT_ARGB8888:
        return VK_FORMAT_B8G8R8A8_UNORM;
    case DRM_FORMAT_XBGR8888:
    case DRM_FORMAT_ABGR8888:
        return VK_FORMAT_R8G8B8A8_UNORM;
    case DRM_FORMAT_XRGB2101010:
    case DRM_FORMAT_ARGB2101010:
        return VK_FORMAT_A2R10G10B10_UNORM_PACK32;
    case DRM_FORMAT_XBGR2101010:
    case DRM_FORMAT_ABGR2101010:
        return VK_FORMAT_A2B10G10R10_UNORM_PACK32;
    case DRM_FORMAT_XBGR16161616F:
    case DRM_FORMAT_ABGR16161616F:
        return VK_FORMAT_R16G16B16A16_SFLOAT;
    case DRM_FORMAT_RGB565:
        return VK_FORMAT_R5G6B5_UNORM_PACK16;
    default:
        return VK_FORMAT_UNDEFINED;
    }
}

struct wlr_buffer *vk_allocate_buffer(struct vk_device *device, uint32_t fourcc, int width, int height) {
    const struct wlr_drm_format_set *formats =
        wlr_renderer_get_texture_formats(device->renderer, WLR_BUFFER_CAP_DMABUF);
    const struct wlr_drm_format *available = formats ? wlr_drm_format_set_get(formats, fourcc) : NULL;
    if (!available) return NULL;
    const VkFormat pixel_format = drm_format(fourcc);
    if (!available->len || pixel_format == VK_FORMAT_UNDEFINED) return NULL;
    VkDrmFormatModifierPropertiesListEXT modifiers = {
        .sType = VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT};
    VkFormatProperties2 properties = {.sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = &modifiers};
    vkGetPhysicalDeviceFormatProperties2(device->physical, pixel_format, &properties);
    if (!modifiers.drmFormatModifierCount) return NULL;
    modifiers.pDrmFormatModifierProperties =
        calloc(modifiers.drmFormatModifierCount, sizeof(*modifiers.pDrmFormatModifierProperties));
    if (!modifiers.pDrmFormatModifierProperties) return NULL;
    vkGetPhysicalDeviceFormatProperties2(device->physical, pixel_format, &properties);
    struct wlr_drm_format format = {.format = fourcc};
    format.modifiers = calloc(available->len, sizeof(*format.modifiers));
    if (format.modifiers) {
        const VkFormatFeatureFlags required = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT |
                                              VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
                                              VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;
        for (size_t i = 0; i < available->len; i++) {
            for (uint32_t j = 0; j < modifiers.drmFormatModifierCount; j++) {
                const VkDrmFormatModifierPropertiesEXT *candidate = &modifiers.pDrmFormatModifierProperties[j];
                if (candidate->drmFormatModifier == available->modifiers[i] &&
                    candidate->drmFormatModifier != DRM_FORMAT_MOD_INVALID &&
                    (candidate->drmFormatModifierTilingFeatures & required) == required) {
                    format.modifiers[format.len++] = available->modifiers[i];
                    break;
                }
            }
        }
    }
    free(modifiers.pDrmFormatModifierProperties);
    format.capacity = available->len;
    struct wlr_buffer *buffer =
        format.len ? wlr_allocator_create_buffer(device->allocator, width, height, &format) : NULL;
    wlr_drm_format_finish(&format);
    return buffer;
}

static bool separate_planes(const struct wlr_dmabuf_attributes *dma, bool *disjoint) {
    struct stat first;
    if (fstat(dma->fd[0], &first) < 0) return false;
    for (int i = 1; i < dma->n_planes; i++) {
        struct stat next;
        if (fstat(dma->fd[i], &next) < 0) return false;
        if (first.st_dev != next.st_dev || first.st_ino != next.st_ino) *disjoint = true;
    }
    return true;
}

static bool bind_memory(struct vk_image *image, const struct wlr_dmabuf_attributes *dma, bool disjoint) {
    struct vk_device *device = image->device;
    const unsigned count = disjoint ? (unsigned)dma->n_planes : 1;
    VkBindImageMemoryInfo binds[WLR_DMABUF_MAX_PLANES];
    VkBindImagePlaneMemoryInfo planes[WLR_DMABUF_MAX_PLANES];
    for (unsigned i = 0; i < count; i++) {
        const VkImageAspectFlags aspect = VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT << i;
        VkImagePlaneMemoryRequirementsInfo plane = {.sType = VK_STRUCTURE_TYPE_IMAGE_PLANE_MEMORY_REQUIREMENTS_INFO,
                                                    .planeAspect = aspect};
        VkMemoryRequirements2 req = {.sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2};
        vkGetImageMemoryRequirements2(
            device->dev,
            &(VkImageMemoryRequirementsInfo2){.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,
                                              .image = image->image,
                                              .pNext = disjoint ? &plane : NULL},
            &req);
        uint32_t bits = req.memoryRequirements.memoryTypeBits;
        VkMemoryDedicatedAllocateInfo dedicated = {.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
                                                   .image = image->image};
        VkImportMemoryFdInfoKHR imported = {.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
                                            .pNext = &dedicated,
                                            .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
                                            .fd = -1};
        if (dma) {
            VkMemoryFdPropertiesKHR props = {.sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR};
            if (device->fd_properties(device->dev, imported.handleType, dma->fd[i], &props) != VK_SUCCESS)
                return false;
            bits &= props.memoryTypeBits;
        }
        uint32_t type = vk_memory_type(device, bits, dma ? 0 : VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (type == UINT32_MAX) return false;
        if (dma && (imported.fd = fcntl(dma->fd[i], F_DUPFD_CLOEXEC, 0)) < 0) return false;
        if (!vk_ok(device,
                   vkAllocateMemory(device->dev,
                                    &(VkMemoryAllocateInfo){.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                                            .pNext = dma ? (void *)&imported : (void *)&dedicated,
                                                            .allocationSize = req.memoryRequirements.size,
                                                            .memoryTypeIndex = type},
                                    NULL, &image->memory[i]),
                   "allocate image memory")) {
            if (imported.fd >= 0) close(imported.fd);
            return false;
        }
        planes[i] = (VkBindImagePlaneMemoryInfo){.sType = VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,
                                                 .planeAspect = aspect};
        binds[i] = (VkBindImageMemoryInfo){.sType = VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,
                                           .pNext = disjoint ? &planes[i] : NULL,
                                           .image = image->image,
                                           .memory = image->memory[i]};
    }
    return vk_ok(device, vkBindImageMemory2(device->dev, count, binds), "bind image memory");
}

struct vk_image *vk_make_image(struct vk_device *device, VkFormat format, int width, int height,
                               const struct wlr_dmabuf_attributes *dma) {
    if (format == VK_FORMAT_UNDEFINED || width <= 0 || height <= 0) return NULL;
    VkSubresourceLayout planes[WLR_DMABUF_MAX_PLANES] = {0};
    VkImageDrmFormatModifierExplicitCreateInfoEXT modifier = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT, .pPlaneLayouts = planes};
    VkExternalMemoryImageCreateInfo external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
                                                .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
                                                .pNext = &modifier};
    bool disjoint = false;
    if (dma) {
        if (dma->modifier == DRM_FORMAT_MOD_INVALID || dma->n_planes < 1 || dma->n_planes > WLR_DMABUF_MAX_PLANES ||
            !separate_planes(dma, &disjoint))
            return NULL;
        modifier.drmFormatModifier = dma->modifier;
        modifier.drmFormatModifierPlaneCount = dma->n_planes;
        for (int i = 0; i < dma->n_planes; i++)
            planes[i] = (VkSubresourceLayout){.offset = dma->offset[i], .rowPitch = dma->stride[i]};
    }
    struct vk_image *image = calloc(1, sizeof(*image));
    if (!image) return NULL;
    image->device = device;
    image->refs = 1;
    image->width = width;
    image->height = height;
    image->external = dma != NULL;
    image->format = vk_render_format(device, format);
    if (!image->format ||
        !vk_ok(
            device,
            vkCreateImage(device->dev,
                          &(VkImageCreateInfo){
                              .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                              .pNext = dma ? &external : NULL,
                              .flags = disjoint ? VK_IMAGE_CREATE_DISJOINT_BIT : 0,
                              .imageType = VK_IMAGE_TYPE_2D,
                              .format = format,
                              .extent = {width, height, 1},
                              .mipLevels = 1,
                              .arrayLayers = 1,
                              .samples = VK_SAMPLE_COUNT_1_BIT,
                              .tiling = dma ? VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT : VK_IMAGE_TILING_OPTIMAL,
                              .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | (dma ? 0 : VK_IMAGE_USAGE_SAMPLED_BIT),
                              .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
                              .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED},
                          NULL, &image->image),
            "create attachment") ||
        !bind_memory(image, dma, disjoint))
        goto fail;
    if (!vk_ok(
            device,
            vkCreateImageView(device->dev,
                              &(VkImageViewCreateInfo){.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                                                       .image = image->image,
                                                       .format = format,
                                                       .viewType = VK_IMAGE_VIEW_TYPE_2D,
                                                       .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}},
                              NULL, &image->view),
            "create attachment view") ||
        !vk_ok(device,
               vkCreateFramebuffer(device->dev,
                                   &(VkFramebufferCreateInfo){.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                                              .renderPass = image->format->pass,
                                                              .attachmentCount = 1,
                                                              .pAttachments = &image->view,
                                                              .width = width,
                                                              .height = height,
                                                              .layers = 1},
                                   NULL, &image->framebuffer),
               "create framebuffer"))
        goto fail;
    return image;
fail:
    vk_image_unref(image);
    return NULL;
}

void vk_image_unref(struct vk_image *image) {
    if (!image || --image->refs) return;
    VkDevice dev = image->device->dev;
    vkDestroyFramebuffer(dev, image->framebuffer, NULL);
    vkDestroyImageView(dev, image->view, NULL);
    vkDestroyImage(dev, image->image, NULL);
    for (unsigned i = 0; i < WLR_DMABUF_MAX_PLANES; i++)
        vkFreeMemory(dev, image->memory[i], NULL);
    free(image);
}

static void forget_target(struct wlr_addon *addon) {
    struct vk_import *entry = wl_container_of(addon, entry, addon);
    wlr_addon_finish(addon);
    wl_list_remove(&entry->link);
    vk_image_unref(entry->image);
    free(entry);
}
static const struct wlr_addon_interface target_impl = {.name = "rediwm-vk-target", .destroy = forget_target};

struct vk_image *vk_output_image(struct vk_device *device, struct wlr_buffer *buffer) {
    struct wlr_addon *existing = wlr_addon_find(&buffer->addons, device, &target_impl);
    if (existing) {
        struct vk_import *entry = wl_container_of(existing, entry, addon);
        return entry->image;
    }
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma)) return NULL;
    struct vk_import *entry = calloc(1, sizeof(*entry));
    if (!entry) return NULL;
    entry->image = vk_make_image(device, drm_format(dma.format), dma.width, dma.height, &dma);
    if (!entry->image) {
        free(entry);
        return NULL;
    }
    wlr_addon_init(&entry->addon, &buffer->addons, device, &target_impl);
    wl_list_insert(&device->targets, &entry->link);
    return entry->image;
}
void vk_imports_finish(struct vk_device *device) {
    struct vk_import *entry, *next;
    wl_list_for_each_safe(entry, next, &device->targets, link) forget_target(&entry->addon);
}

bool vk_target_size(struct vk_device *device, struct rediwm_linear_target *target, bool linear, int width,
                    int height) {
    struct vk_image *image = vk_make_image(
        device, linear ? VK_FORMAT_R16G16B16A16_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM, width, height, NULL);
    if (!image) return false;
    vk_image_unref(target->vk);
    target->vk = image;
    target->linear = linear;
    target->width = width;
    target->height = height;
    return true;
}
