// wlr_renderer and wlr_texture implementations for RediWM-owned Vulkan.
// The pass and the renderer submit to one queue on the compositor thread.
#pragma once
#include "internal.h"
#include "../render_device.h"

struct owned_vk {
    struct wlr_renderer base;
    struct owned_device *display;
    VkInstance instance;
    struct vk_device gpu;
    struct rediwm_scene_renderer *scene;
    struct wlr_drm_format_set shm, sample, exportable, video_copy;
    PFN_vkGetMemoryFdKHR get_fd;
    PFN_vkGetImageDrmFormatModifierPropertiesEXT get_modifier;
    struct wl_list textures, imports;
    struct vk_staging readback;
    bool ycbcr;
};

struct vk_pixels {
    uint32_t fourcc;
    VkFormat format;
    unsigned bytes; // zero for planar video
    bool alpha;
};

struct owned_vk_texture {
    struct wlr_texture base;
    struct wl_list link;
    struct vk_image *image;
    struct wlr_buffer *source; // only DMA-BUF textures keep their producer locked
    const struct vk_pixels *pixels;
    unsigned refs;
    struct vk_staging upload;
    pixman_region32_t damage;
};

struct owned_vk *vk_owner(struct wlr_renderer *);
struct owned_vk_texture *vk_owned_texture(struct wlr_texture *);
bool vk_init_interop(struct vk_device *);
bool vk_init_formats(struct owned_vk *);
bool vk_export_dmabuf(struct wlr_renderer *, const uint64_t *, unsigned, struct wlr_dmabuf_attributes *);
const struct vk_pixels *vk_pixels(uint32_t);
VkImageUsageFlags vk_sample_usage(const struct owned_vk *, const struct vk_pixels *, uint64_t);
struct wlr_texture *vk_texture_from_buffer(struct wlr_renderer *, struct wlr_buffer *);
void vk_owned_textures_finish(struct owned_vk *);
bool vk_texture_read(struct wlr_texture *, const struct wlr_texture_read_pixels_options *);
uint32_t vk_preferred_format(struct wlr_texture *);
bool vk_stage_create(struct vk_device *, struct vk_staging *, VkDeviceSize, bool read);
void vk_stage_finish(struct vk_device *, struct vk_staging *);
void vk_record_upload(VkCommandBuffer, struct owned_vk_texture *);
void vk_upload_submitted(struct owned_vk_texture *, struct vk_staging *);
