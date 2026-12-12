// The exported DMA-BUF owns the storage after the Vulkan handles are gone.
// Consumers (including our own framebuffer and capture imports) only need
// the buffer's explicit layout, plane descriptors and reservation fences.
#define _POSIX_C_SOURCE 200809L
#include "owned.h"
#include <fcntl.h>

static bool allocate(struct vk_device *device, VkImage image, VkDeviceMemory *memory) {
    VkMemoryRequirements requirements;
    vkGetImageMemoryRequirements(device->dev, image, &requirements);
    uint32_t type = vk_memory_type(device, requirements.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (type == UINT32_MAX) type = vk_memory_type(device, requirements.memoryTypeBits, 0);
    if (type == UINT32_MAX) return false;
    const VkMemoryDedicatedAllocateInfo dedicated = {.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
        .image = image};
    const VkExportMemoryAllocateInfo external = {.sType = VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,
        .pNext = &dedicated, .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    const VkMemoryAllocateInfo info = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &external,
        .allocationSize = requirements.size, .memoryTypeIndex = type};
    return vk_ok(device, vkAllocateMemory(device->dev, &info, NULL, memory), "allocate exportable image") &&
        vk_ok(device, vkBindImageMemory(device->dev, image, *memory, 0), "bind exportable image");
}

static bool describe(struct owned_vk *owner, VkImage image, VkDeviceMemory memory, const uint64_t *offered,
        unsigned count, struct wlr_dmabuf_attributes *dma) {
    struct vk_device *device = &owner->gpu;
    VkImageDrmFormatModifierPropertiesEXT chosen = {.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT};
    if (!vk_ok(device, owner->get_modifier(device->dev, image, &chosen), "query export modifier")) return false;
    bool allowed = false;
    for (unsigned i = 0; i < count; i++) allowed |= offered[i] == chosen.drmFormatModifier;
    if (!allowed) return false;
    VkDrmFormatModifierPropertiesListEXT modifiers;
    if (!vk_format_modifiers(device, vk_drm_format(dma->format), &modifiers)) return false;
    uint32_t planes = vk_modifier_planes(&modifiers, chosen.drmFormatModifier, VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT);
    free(modifiers.pDrmFormatModifierProperties);
    if (!planes) return false;
    for (uint32_t i = 0; i < planes; i++) {
        const VkImageSubresource subresource = {.aspectMask = VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT << i};
        VkSubresourceLayout layout;
        vkGetImageSubresourceLayout(device->dev, image, &subresource, &layout);
        if (!layout.rowPitch || layout.rowPitch > INT32_MAX || layout.offset > INT32_MAX) return false;
        dma->offset[i] = layout.offset;
        dma->stride[i] = layout.rowPitch;
    }
    const VkMemoryGetFdInfoKHR info = {.sType = VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,
        .memory = memory, .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    if (!vk_ok(device, owner->get_fd(device->dev, &info, &dma->fd[0]), "export image DMA-BUF") || dma->fd[0] < 0)
        return false;
    dma->modifier = chosen.drmFormatModifier;
    dma->n_planes = 1;
    if (fcntl(dma->fd[0], F_SETFD, FD_CLOEXEC) < 0) return false;
    for (uint32_t i = 1; i < planes; i++) {
        dma->fd[i] = fcntl(dma->fd[0], F_DUPFD_CLOEXEC, 0);
        if (dma->fd[i] < 0) return false;
        dma->n_planes++;
    }
    return true;
}

bool vk_export_dmabuf(struct wlr_renderer *renderer, const uint64_t *offered, unsigned count,
        struct wlr_dmabuf_attributes *dma) {
    struct owned_vk *owner = vk_owner(renderer);
    struct vk_device *device = &owner->gpu;
    if (device->lost) return false;
    uint64_t *modifiers = calloc(count, sizeof(*modifiers));
    if (!modifiers) return false;
    unsigned usable = 0;
    for (unsigned i = 0; i < count; i++)
        if (wlr_drm_format_set_has(&owner->exportable, dma->format, offered[i]))
            modifiers[usable++] = offered[i];

    const VkImageDrmFormatModifierListCreateInfoEXT list = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT,
        .drmFormatModifierCount = usable, .pDrmFormatModifiers = modifiers};
    const VkExternalMemoryImageCreateInfo external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
        .pNext = &list, .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    const VkImageCreateInfo info = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &external,
        .imageType = VK_IMAGE_TYPE_2D, .format = vk_drm_format(dma->format), .extent = {dma->width, dma->height, 1},
        .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED};
    VkImage image = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    struct wlr_dmabuf_attributes result = *dma;
    bool ok = usable && vk_ok(device, vkCreateImage(device->dev, &info, NULL, &image), "create exportable image") &&
        allocate(device, image, &memory) && describe(owner, image, memory, modifiers, usable, &result);
    vkDestroyImage(device->dev, image, NULL);
    vkFreeMemory(device->dev, memory, NULL);
    free(modifiers);
    if (ok) *dma = result;
    else wlr_dmabuf_attributes_finish(&result);
    return ok;
}
