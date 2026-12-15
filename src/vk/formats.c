// An explicit layout must support the actual image usage and DMA-BUF import.
// Some devices offer more modifiers for sampling than for blending or export.
#include "owned.h"

static const struct vk_pixels formats[] = {
    {DRM_FORMAT_ARGB8888, VK_FORMAT_B8G8R8A8_UNORM, 4, true},
    {DRM_FORMAT_XRGB8888, VK_FORMAT_B8G8R8A8_UNORM, 4, false},
    {DRM_FORMAT_ABGR8888, VK_FORMAT_R8G8B8A8_UNORM, 4, true},
    {DRM_FORMAT_XBGR8888, VK_FORMAT_R8G8B8A8_UNORM, 4, false},
    {DRM_FORMAT_ARGB2101010, VK_FORMAT_A2R10G10B10_UNORM_PACK32, 4, true},
    {DRM_FORMAT_XRGB2101010, VK_FORMAT_A2R10G10B10_UNORM_PACK32, 4, false},
    {DRM_FORMAT_ABGR2101010, VK_FORMAT_A2B10G10R10_UNORM_PACK32, 4, true},
    {DRM_FORMAT_XBGR2101010, VK_FORMAT_A2B10G10R10_UNORM_PACK32, 4, false},
    {DRM_FORMAT_ABGR16161616F, VK_FORMAT_R16G16B16A16_SFLOAT, 8, true},
    {DRM_FORMAT_XBGR16161616F, VK_FORMAT_R16G16B16A16_SFLOAT, 8, false},
    {DRM_FORMAT_RGB565, VK_FORMAT_R5G6B5_UNORM_PACK16, 2, false},
    {DRM_FORMAT_NV12, VK_FORMAT_G8_B8R8_2PLANE_420_UNORM, 0, false},
    {DRM_FORMAT_P010, VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16, 0, false},
    {DRM_FORMAT_P016, VK_FORMAT_G16_B16R16_2PLANE_420_UNORM, 0, false},
    {DRM_FORMAT_YUV420, VK_FORMAT_G8_B8_R8_3PLANE_420_UNORM, 0, false},
};

const struct vk_pixels *vk_pixels(uint32_t fourcc) {
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); i++)
        if (formats[i].fourcc == fourcc) return &formats[i];
    return NULL;
}

VkFormat vk_drm_format(uint32_t fourcc) {
    const struct vk_pixels *pixels = vk_pixels(fourcc);
    return pixels ? pixels->format : VK_FORMAT_UNDEFINED;
}

VkImageUsageFlags vk_sample_usage(const struct owned_vk *owner, const struct vk_pixels *pixels, uint64_t modifier) {
    if (wlr_drm_format_set_has(&owner->video_copy, pixels->fourcc, modifier)) return VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    return VK_IMAGE_USAGE_SAMPLED_BIT | (pixels->bytes ? VK_IMAGE_USAGE_TRANSFER_SRC_BIT : 0);
}

VkExternalMemoryFeatureFlags vk_external_features(struct vk_device *device, VkFormat format,
        uint64_t modifier, VkImageUsageFlags usage, int width, int height) {
    const VkPhysicalDeviceImageDrmFormatModifierInfoEXT layout = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
        .drmFormatModifier = modifier, .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
    const VkPhysicalDeviceExternalImageFormatInfo dma = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
        .pNext = &layout, .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    const VkPhysicalDeviceImageFormatInfo2 info = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        .pNext = &dma, .format = format, .type = VK_IMAGE_TYPE_2D, .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
        .usage = usage};
    VkExternalImageFormatProperties external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES};
    VkImageFormatProperties2 properties = {.sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &external};
    if (vkGetPhysicalDeviceImageFormatProperties2(device->physical, &info, &properties) != VK_SUCCESS) return 0;
    if ((uint32_t)width > properties.imageFormatProperties.maxExtent.width ||
            (uint32_t)height > properties.imageFormatProperties.maxExtent.height) return 0;
    return external.externalMemoryProperties.externalMemoryFeatures;
}

static const VkFormatFeatureFlags sampled =
    VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;

// Some devices can import P010 planes but only expose YCbCr filtering on
// optimal 16-bit images. Both plane pairs have compatible 16/32-bit texels.
bool vk_can_copy_video(struct vk_device *device, VkFormat format, int width, int height) {
    VkFormatFeatureFlags required = sampled | VK_FORMAT_FEATURE_MIDPOINT_CHROMA_SAMPLES_BIT |
        VK_FORMAT_FEATURE_SAMPLED_IMAGE_YCBCR_CONVERSION_LINEAR_FILTER_BIT;
    VkFormatProperties properties;
    vkGetPhysicalDeviceFormatProperties(device->physical, format, &properties);
    required |= VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
    VkImageFormatProperties limits;
    return (properties.optimalTilingFeatures & required) == required &&
        vkGetPhysicalDeviceImageFormatProperties(device->physical, format, VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_OPTIMAL,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT, 0, &limits) == VK_SUCCESS &&
        (uint32_t)width <= limits.maxExtent.width && (uint32_t)height <= limits.maxExtent.height;
}

static bool add_pair(struct owned_vk *owner, const struct vk_pixels *pixels,
        const VkDrmFormatModifierPropertiesEXT *layout) {
    uint64_t modifier = layout->drmFormatModifier;
    if (modifier == DRM_FORMAT_MOD_INVALID || !layout->drmFormatModifierPlaneCount ||
            layout->drmFormatModifierPlaneCount > WLR_DMABUF_MAX_PLANES) return true;
    VkFormatFeatureFlags features = layout->drmFormatModifierTilingFeatures;
    VkFormatFeatureFlags required = sampled | (pixels->bytes ? VK_FORMAT_FEATURE_TRANSFER_SRC_BIT :
        VK_FORMAT_FEATURE_MIDPOINT_CHROMA_SAMPLES_BIT | VK_FORMAT_FEATURE_SAMPLED_IMAGE_YCBCR_CONVERSION_LINEAR_FILTER_BIT);
    if ((features & required) != required) {
        if (pixels->fourcc != DRM_FORMAT_P010 || !(features & VK_FORMAT_FEATURE_TRANSFER_SRC_BIT) ||
                !vk_can_copy_video(&owner->gpu, VK_FORMAT_G16_B16R16_2PLANE_420_UNORM, 1, 1)) return true;
        if (!wlr_drm_format_set_add(&owner->video_copy, pixels->fourcc, modifier)) return false;
    }
    const VkImageUsageFlags usage = vk_sample_usage(owner, pixels, modifier);
    if (!(vk_external_features(&owner->gpu, pixels->format, modifier, usage, 1, 1) &
            VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT)) return true;
    if (!wlr_drm_format_set_add(&owner->sample, pixels->fourcc, modifier)) return false;
    if (!pixels->bytes)
        owner->base.color_encodings = WLR_COLOR_ENCODING_BT601 | WLR_COLOR_ENCODING_BT709 | WLR_COLOR_ENCODING_BT2020;

    const VkFormatFeatureFlags render = VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
        VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;
    if ((pixels->bytes != 4 && pixels->fourcc != DRM_FORMAT_ABGR16161616F) || (features & render) != render) return true;
    VkExternalMemoryFeatureFlags external = vk_external_features(&owner->gpu, pixels->format, modifier,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, 1, 1);
    if (!(external & VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT)) return true;
    if ((external & VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT) &&
            !wlr_drm_format_set_add(&owner->exportable, pixels->fourcc, modifier)) return false;
    return wlr_drm_format_set_add(&owner->display->render, pixels->fourcc, modifier);
}

bool vk_init_formats(struct owned_vk *owner) {
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); i++) {
        const struct vk_pixels *pixels = &formats[i];
        if (pixels->bytes) {
            const VkFormatFeatureFlags required = sampled | VK_FORMAT_FEATURE_TRANSFER_SRC_BIT |
                VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
            VkFormatProperties properties;
            vkGetPhysicalDeviceFormatProperties(owner->gpu.physical, pixels->format, &properties);
            if ((properties.optimalTilingFeatures & required) == required &&
                    !wlr_drm_format_set_add(&owner->shm, pixels->fourcc, DRM_FORMAT_MOD_INVALID)) return false;
        } else if (!owner->ycbcr) continue;

        VkDrmFormatModifierPropertiesListEXT modifiers;
        if (!vk_format_modifiers(&owner->gpu, pixels->format, &modifiers)) continue;
        bool ok = true;
        for (uint32_t j = 0; ok && j < modifiers.drmFormatModifierCount; j++)
            ok = add_pair(owner, pixels, &modifiers.pDrmFormatModifierProperties[j]);
        free(modifiers.pDrmFormatModifierProperties);
        if (!ok) return false;
    }
    return wlr_drm_format_set_get(&owner->shm, DRM_FORMAT_ARGB8888) &&
        wlr_drm_format_set_get(&owner->shm, DRM_FORMAT_XRGB8888) &&
        wlr_drm_format_set_get(&owner->display->render, DRM_FORMAT_ARGB8888) &&
        wlr_drm_format_set_get(&owner->display->render, DRM_FORMAT_XRGB8888);
}
