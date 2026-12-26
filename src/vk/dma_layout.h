// Shared RGB format and backing checks for both Vulkan adapters.
#pragma once
#include <drm_fourcc.h>
#include <stdbool.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <vulkan/vulkan.h>

static inline VkFormat drm_format(uint32_t fourcc) {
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

// An RGB modifier can carry compression metadata in extra memory planes.
// Vulkan still sees one format plane and one dedicated allocation. Plane
// descriptors may be duplicates, so compare their backing objects.
static inline bool vk_shared_backing(uint64_t modifier, int planes, const int *fd) {
    if (modifier == DRM_FORMAT_MOD_INVALID || planes < 1 || planes > 4)
        return false;
    struct stat first;
    if (fstat(fd[0], &first) < 0) return false;
    for (int i = 1; i < planes; i++) {
        struct stat next;
        if (fstat(fd[i], &next) < 0 || first.st_dev != next.st_dev || first.st_ino != next.st_ino)
            return false;
    }
    return true;
}

static inline bool attachment_modifiers(VkPhysicalDevice physical, VkFormat format, VkDrmFormatModifierPropertiesListEXT *list) {
    *list = (VkDrmFormatModifierPropertiesListEXT){.sType = VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT};
    VkFormatProperties2 props = {.sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = list};
    vkGetPhysicalDeviceFormatProperties2(physical, format, &props);
    if (!list->drmFormatModifierCount) return false;
    list->pDrmFormatModifierProperties =
        calloc(list->drmFormatModifierCount, sizeof(*list->pDrmFormatModifierProperties));
    if (!list->pDrmFormatModifierProperties) return false;
    vkGetPhysicalDeviceFormatProperties2(physical, format, &props);
    return true;
}
