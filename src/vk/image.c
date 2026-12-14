#define _POSIX_C_SOURCE 200809L
// Optimal images and explicit-modifier DMA-BUF imports. An attachment and
// a sampled import can have different usage masks and independent lifetimes.
#include "owned.h"
#include <fcntl.h>
#include <inttypes.h>
#include <sys/stat.h>

// RGB compression metadata must share the allocation. Multi-planar
// video may instead have distinct backing objects. A bad FD is neither.
enum backing { INVALID_BACKING, SHARED_BACKING, DISJOINT_BACKING };

static enum backing plane_backing(const struct wlr_dmabuf_attributes *dma) {
    if (dma->modifier == DRM_FORMAT_MOD_INVALID || dma->n_planes < 1 || dma->n_planes > WLR_DMABUF_MAX_PLANES)
        return INVALID_BACKING;
    struct stat first;
    if (fstat(dma->fd[0], &first) < 0) return INVALID_BACKING;
    enum backing backing = SHARED_BACKING;
    for (int i = 1; i < dma->n_planes; i++) {
        struct stat next;
        if (fstat(dma->fd[i], &next) < 0) return INVALID_BACKING;
        if (first.st_dev != next.st_dev || first.st_ino != next.st_ino) backing = DISJOINT_BACKING;
    }
    return backing;
}

bool vk_attachment_backing(const struct wlr_dmabuf_attributes *dma) {
    return plane_backing(dma) == SHARED_BACKING;
}

bool vk_format_modifiers(struct vk_device *device, VkFormat format, VkDrmFormatModifierPropertiesListEXT *list) {
    *list = (VkDrmFormatModifierPropertiesListEXT){.sType = VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT};
    VkFormatProperties2 props = {.sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = list};
    vkGetPhysicalDeviceFormatProperties2(device->physical, format, &props);
    if (!list->drmFormatModifierCount) return false;
    list->pDrmFormatModifierProperties =
        calloc(list->drmFormatModifierCount, sizeof(*list->pDrmFormatModifierProperties));
    if (!list->pDrmFormatModifierProperties) return false;
    vkGetPhysicalDeviceFormatProperties2(device->physical, format, &props);
    return true;
}

uint32_t vk_modifier_planes(const VkDrmFormatModifierPropertiesListEXT *list, uint64_t modifier,
                            VkFormatFeatureFlags required) {
    if (modifier == DRM_FORMAT_MOD_INVALID) return 0;
    for (uint32_t i = 0; i < list->drmFormatModifierCount; i++) {
        const VkDrmFormatModifierPropertiesEXT *candidate = &list->pDrmFormatModifierProperties[i];
        if (candidate->drmFormatModifier == modifier &&
            (candidate->drmFormatModifierTilingFeatures & required) == required &&
            candidate->drmFormatModifierPlaneCount <= WLR_DMABUF_MAX_PLANES)
            return candidate->drmFormatModifierPlaneCount;
    }
    return 0;
}

static const VkFormatFeatureFlags attachment_features =
    VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;

struct wlr_buffer *vk_allocate_buffer(struct vk_device *device, uint32_t fourcc, int width, int height) {
    if (device->owned) {
        // Our allocator already exposes the intersection of renderable and
        // sampleable layouts. The wlroots allocator needs filtering below.
        const struct wlr_drm_format *format = rediwm_scene_render_format(device->renderer, fourcc);
        return format ? wlr_allocator_create_buffer(device->allocator, width, height, format) : NULL;
    }
    const struct wlr_drm_format_set *formats =
        wlr_renderer_get_texture_formats(device->renderer, WLR_BUFFER_CAP_DMABUF);
    const struct wlr_drm_format *available = formats ? wlr_drm_format_set_get(formats, fourcc) : NULL;
    const VkFormat pixel_format = vk_drm_format(fourcc);
    if (!available || !available->len || pixel_format == VK_FORMAT_UNDEFINED) return NULL;
    VkDrmFormatModifierPropertiesListEXT modifiers;
    if (!vk_format_modifiers(device, pixel_format, &modifiers)) return NULL;
    struct wlr_drm_format_set candidates = {0};
    for (size_t i = 0; i < available->len; i++) {
        if (vk_modifier_planes(&modifiers, available->modifiers[i], attachment_features))
            wlr_drm_format_set_add(&candidates, fourcc, available->modifiers[i]);
    }
    struct wlr_buffer *buffer = NULL;
    const struct wlr_drm_format *format;
    // The allocator chooses the modifier and whether its planes share
    // storage. Exclude a rejected layout and try the remaining candidates.
    while ((format = wlr_drm_format_set_get(&candidates, fourcc)) && format->len) {
        buffer = wlr_allocator_create_buffer(device->allocator, width, height, format);
        if (!buffer) break;
        struct wlr_dmabuf_attributes dma;
        const bool exported = wlr_buffer_get_dmabuf(buffer, &dma);
        if (exported && vk_attachment_backing(&dma) &&
            vk_modifier_planes(&modifiers, dma.modifier, attachment_features) == (uint32_t)dma.n_planes)
            break;
        wlr_buffer_drop(buffer);
        buffer = NULL;
        if (!exported || !wlr_drm_format_set_remove(&candidates, fourcc, dma.modifier)) break;
    }
    free(modifiers.pDrmFormatModifierProperties);
    wlr_drm_format_set_finish(&candidates);
    return buffer;
}

static bool bind_memory(struct vk_image *image, const struct wlr_dmabuf_attributes *dma, VkDeviceSize max_bytes) {
    struct vk_device *device = image->device;
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(device->dev, image->image, &req);
    if (req.size > max_bytes) {
        wlr_log(WLR_ERROR, "scene pass: Vulkan attachment requires %" PRIu64 " bytes, above the format limit", req.size);
        return false;
    }
    uint32_t bits = req.memoryTypeBits;
    VkMemoryDedicatedAllocateInfo dedicated = {.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
                                               .image = image->image};
    VkImportMemoryFdInfoKHR imported = {.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
                                        .pNext = &dedicated,
                                        .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
                                        .fd = -1};
    if (dma) {
        VkMemoryFdPropertiesKHR props = {.sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR};
        if (device->fd_properties(device->dev, imported.handleType, dma->fd[0], &props) != VK_SUCCESS)
            return false;
        bits &= props.memoryTypeBits;
    }
    uint32_t type = vk_memory_type(device, bits, dma ? 0 : VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (type == UINT32_MAX) return false;
    if (dma && (imported.fd = fcntl(dma->fd[0], F_DUPFD_CLOEXEC, 0)) < 0) return false;
    if (!vk_ok(device,
               vkAllocateMemory(device->dev,
                                &(VkMemoryAllocateInfo){.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                                        .pNext = dma ? (void *)&imported : (void *)&dedicated,
                                                        .allocationSize = req.size,
                                                        .memoryTypeIndex = type},
                                NULL, &image->memory),
               "allocate image memory")) {
        if (imported.fd >= 0) close(imported.fd);
        return false;
    }
    return vk_ok(device, vkBindImageMemory(device->dev, image->image, image->memory, 0), "bind image memory");
}

static struct vk_image *create_image(struct vk_device *device, VkFormat format, int width, int height,
                                      const struct wlr_dmabuf_attributes *dma, VkImageUsageFlags usage) {
    if (format == VK_FORMAT_UNDEFINED || width <= 0 || height <= 0) return NULL;
    if ((usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT) &&
            ((uint32_t)width > device->max_target_extent.width || (uint32_t)height > device->max_target_extent.height)) {
        wlr_log(WLR_ERROR, "scene pass: Vulkan attachment %dx%d exceeds framebuffer or viewport limits", width, height);
        return NULL;
    }
    VkDeviceSize max_bytes = UINT64_MAX;
    if (!dma) {
        VkImageFormatProperties properties;
        if (!vk_ok(device, vkGetPhysicalDeviceImageFormatProperties(device->physical, format,
                       VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_OPTIMAL, usage, 0, &properties), "query attachment limits"))
            return NULL;
        if ((uint32_t)width > properties.maxExtent.width || (uint32_t)height > properties.maxExtent.height) {
            wlr_log(WLR_ERROR, "scene pass: Vulkan attachment %dx%d exceeds format limits", width, height);
            return NULL;
        }
        max_bytes = properties.maxResourceSize;
    }
    VkSubresourceLayout planes[WLR_DMABUF_MAX_PLANES] = {0};
    VkImageDrmFormatModifierExplicitCreateInfoEXT modifier = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT, .pPlaneLayouts = planes};
    VkExternalMemoryImageCreateInfo external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
                                                .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
                                                .pNext = &modifier};
    if (dma) {
        // Output swapchains are supplied by wlroots, outside vk_allocate_buffer.
        VkDrmFormatModifierPropertiesListEXT modifiers;
        if (!vk_attachment_backing(dma) || !vk_format_modifiers(device, format, &modifiers)) return NULL;
        VkFormatFeatureFlags required = usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT ?
            attachment_features : usage & VK_IMAGE_USAGE_SAMPLED_BIT ?
            VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT : VK_FORMAT_FEATURE_TRANSFER_SRC_BIT;
        const uint32_t count = vk_modifier_planes(&modifiers, dma->modifier, required);
        free(modifiers.pDrmFormatModifierProperties);
        if (count != (uint32_t)dma->n_planes) return NULL;
        if (device->owned && !(vk_external_features(device, format, dma->modifier, usage, width, height) &
                VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT)) return NULL;
        modifier.drmFormatModifier = dma->modifier;
        modifier.drmFormatModifierPlaneCount = dma->n_planes;
        for (int i = 0; i < dma->n_planes; i++)
            planes[i] = (VkSubresourceLayout){.offset = dma->offset[i], .rowPitch = dma->stride[i]};
    }
    struct vk_image *image = calloc(1, sizeof(*image));
    if (!image) return NULL;
    image->device = device;
    image->pixel_format = format;
    image->refs = 1;
    image->width = width;
    image->height = height;
    image->external = dma != NULL;
    if (!vk_ok(
            device,
            vkCreateImage(device->dev,
                          &(VkImageCreateInfo){
                              .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                              .pNext = dma ? &external : NULL,
                              .imageType = VK_IMAGE_TYPE_2D,
                              .format = format,
                              .extent = {width, height, 1},
                              .mipLevels = 1,
                              .arrayLayers = 1,
                              .samples = VK_SAMPLE_COUNT_1_BIT,
                              .tiling = dma ? VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT : VK_IMAGE_TILING_OPTIMAL,
                              .usage = usage,
                              .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
                              .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED},
                          NULL, &image->image),
            "create image") ||
        !bind_memory(image, dma, max_bytes)) {
        vk_image_unref(image);
        return NULL;
    }
    return image;
}

struct vk_image *vk_upload_image(struct vk_device *device, VkFormat format, int width, int height) {
    return create_image(device, format, width, height, NULL,
        VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT);
}

struct vk_image *vk_make_image(struct vk_device *device, VkFormat format, int width, int height,
                               const struct wlr_dmabuf_attributes *dma) {
    struct vk_image *image = create_image(device, format, width, height, dma,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | (dma ? 0 : VK_IMAGE_USAGE_SAMPLED_BIT));
    if (!image) return NULL;
    image->format = vk_render_format(device, format);
    if (!image->format ||
        !vk_ok(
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
#ifdef REDIWM_FRAME_TRACE
    if (!image->external)
        wlr_log(WLR_INFO, "scene storage tex=%" PRIuPTR " bytes=%" PRIu64 " ok=1", (uintptr_t)image,
                (uint64_t)width * height * (format == VK_FORMAT_R16G16B16A16_SFLOAT ? 8 : 4));
#endif
    return image;
fail:
    vk_image_unref(image);
    return NULL;
}

void vk_image_unref(struct vk_image *image) {
    if (!image || --image->refs) return;
    vk_image_unref(image->video_copy);
    vk_image_unref(image->chroma);
#ifdef REDIWM_FRAME_TRACE
    if (!image->external && image->framebuffer)
        wlr_log(WLR_INFO, "scene storage tex=%" PRIuPTR " bytes=0 release", (uintptr_t)image);
#endif
    VkDevice dev = image->device->dev;
    vkDestroyFramebuffer(dev, image->framebuffer, NULL);
    vkDestroyImageView(dev, image->view, NULL);
    vkDestroyImage(dev, image->image, NULL);
    vkFreeMemory(dev, image->memory, NULL);
    free(image);
}

static void forget_image(struct wlr_addon *addon) {
    struct vk_import *entry = wl_container_of(addon, entry, addon);
    wlr_addon_finish(addon);
    wl_list_remove(&entry->link);
    vk_image_unref(entry->image);
    free(entry);
}
static const struct wlr_addon_interface image_impl = {.name = "rediwm-vk-image", .destroy = forget_image};

// Decoders can export independent luma and chroma objects, including
// NVIDIA block-linear R8 + RG88. Preserve the advertised modifier on each
// plane. create_image checks its exact single-plane layout and usage. Never
// split a modifier's metadata planes away from the allocation they describe.
static struct vk_image *import_plane(struct vk_device *device, const struct wlr_dmabuf_attributes *dma,
                                     int index, VkFormat format) {
    struct wlr_dmabuf_attributes plane = {
        .width = dma->width >> index, .height = dma->height >> index,
        .modifier = dma->modifier, .n_planes = 1, .fd = {dma->fd[index]},
        .offset = {dma->offset[index]}, .stride = {dma->stride[index]}};
    return create_image(device, format, plane.width, plane.height, &plane, VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
}

static struct vk_image *import_sample(struct vk_device *device, const struct wlr_dmabuf_attributes *dma,
                                      VkFormat format, VkImageUsageFlags usage) {
    enum backing backing = plane_backing(dma);
    if (backing == INVALID_BACKING) return NULL;
    if (backing == SHARED_BACKING && usage != VK_IMAGE_USAGE_TRANSFER_SRC_BIT)
        return create_image(device, format, dma->width, dma->height, dma, usage);

    bool nv12 = dma->format == DRM_FORMAT_NV12;
    if (!nv12 && dma->format != DRM_FORMAT_P010 && dma->format != DRM_FORMAT_P016) return NULL;
    VkFormat target = nv12 ? VK_FORMAT_G8_B8R8_2PLANE_420_UNORM : VK_FORMAT_G16_B16R16_2PLANE_420_UNORM;
    if (!vk_can_copy_video(device, target, dma->width, dma->height)) return NULL;
    struct vk_image *image;
    if (backing == DISJOINT_BACKING) {
        if (dma->n_planes != 2) return NULL;
        image = import_plane(device, dma, 0, nv12 ? VK_FORMAT_R8_UNORM : VK_FORMAT_R16_UNORM);
        if (!image) return NULL;
        image->chroma = import_plane(device, dma, 1, nv12 ? VK_FORMAT_R8G8_UNORM : VK_FORMAT_R16G16_UNORM);
        if (!image->chroma) goto fail;
    } else {
        image = create_image(device, format, dma->width, dma->height, dma, usage);
        if (!image) return NULL;
    }
    image->video_copy = create_image(device, target, dma->width, dma->height, NULL,
        VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT);
    if (image->video_copy) return image;
fail:
    vk_image_unref(image);
    return NULL;
}

// Explicit linear planes have a known footprint. Reject truncated rows
// and buffers before handing the layout to the driver. For tiled images
// only the driver knows the storage and metadata plane sizes.
static bool valid_layout(struct owned_vk *owner, struct wlr_buffer *buffer,
        const struct wlr_dmabuf_attributes *dma, VkImageUsageFlags usage) {
    if (dma->width != buffer->width || dma->height != buffer->height ||
            dma->width < 1 || dma->height < 1 || dma->width > owner->display->max_size ||
            dma->height > owner->display->max_size || dma->n_planes < 1 ||
            dma->n_planes > WLR_DMABUF_MAX_PLANES) return false;
    const struct wlr_drm_format_set *formats =
        usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT ? &owner->display->render : &owner->sample;
    if (!wlr_drm_format_set_has(formats, dma->format, dma->modifier)) return false;
    const struct vk_pixels *pixels = vk_pixels(dma->format);
    if (!pixels || (!pixels->bytes && (dma->width % 2 || dma->height % 2))) return false;
    if (dma->modifier != DRM_FORMAT_MOD_LINEAR) return true;
    const bool three_planes = dma->format == DRM_FORMAT_YUV420;
    const int planes = pixels->bytes ? 1 : three_planes ? 3 : 2;
    if (dma->n_planes != planes) return false;
    const unsigned bytes = pixels->bytes ? pixels->bytes :
        (three_planes || dma->format == DRM_FORMAT_NV12) ? 1 : 2;
    for (int i = 0; i < planes; i++) {
        const uint64_t row = (uint64_t)dma->width * bytes / (i && three_planes ? 2 : 1);
        const uint64_t rows = dma->height / (i ? 2 : 1);
        if (dma->stride[i] < row) return false;
        const uint64_t end = dma->offset[i] + (rows - 1) * dma->stride[i] + row;
        struct stat backing;
        if (fstat(dma->fd[i], &backing) < 0 || (backing.st_size > 0 && end > (uint64_t)backing.st_size)) return false;
    }
    return true;
}

// Cache entries borrow the producer. The frame or texture separately locks
// the buffer while the device is reading or writing it.
static struct vk_image *import_image(struct vk_device *device, struct wlr_buffer *buffer,
                                      struct wl_list *cache, VkImageUsageFlags usage) {
    struct wlr_addon *existing = wlr_addon_find(&buffer->addons, cache, &image_impl);
    if (existing) {
        struct vk_import *entry = wl_container_of(existing, entry, addon);
        return entry->image;
    }
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma) ||
            (device->owned && !valid_layout(device->owned, buffer, &dma, usage))) return NULL;
    struct vk_import *entry = calloc(1, sizeof(*entry));
    if (!entry) return NULL;
    const VkFormat format = vk_drm_format(dma.format);
    entry->image = usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT ?
        vk_make_image(device, format, dma.width, dma.height, &dma) :
        import_sample(device, &dma, format, usage);
    if (!entry->image) {
        free(entry);
        return NULL;
    }
    wlr_addon_init(&entry->addon, &buffer->addons, cache, &image_impl);
    wl_list_insert(cache, &entry->link);
    if (device->owned && !(usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT))
        wlr_log(WLR_DEBUG, "Imported Vulkan texture %#x modifier %#llx (%d planes%s)", dma.format,
            (unsigned long long)dma.modifier, dma.n_planes, entry->image->chroma ? ", separate objects" : "");
    return entry->image;
}

struct vk_image *vk_output_image(struct vk_device *device, struct wlr_buffer *buffer) {
    return import_image(device, buffer, &device->targets, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT);
}

struct vk_image *vk_sample_image(struct vk_device *device, struct wlr_buffer *buffer,
                                  struct wl_list *cache, VkImageUsageFlags usage) {
    struct vk_image *image = import_image(device, buffer, cache, usage);
    if (image) image->refs++;
    return image;
}

void vk_imports_finish(struct wl_list *cache) {
    struct vk_import *entry, *next;
    wl_list_for_each_safe(entry, next, cache, link) forget_image(&entry->addon);
}

bool vk_target_size(struct vk_device *device, struct rediwm_linear_target *target, bool linear, int width,
                    int height) {
    struct vk_image *image = vk_make_image(
        device, linear ? VK_FORMAT_R16G16B16A16_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM, width, height, NULL);
    if (!image) {
#ifdef REDIWM_FRAME_TRACE
        wlr_log(WLR_INFO, "scene storage tex=0 bytes=0 ok=0");
#endif
        return false;
    }
    vk_image_unref(target->vk);
    target->vk = image;
    target->linear = linear;
    target->width = width;
    target->height = height;
    return true;
}
