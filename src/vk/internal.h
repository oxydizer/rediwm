#pragma once
#include "../scene_pass_internal.h"
#include <vulkan/vulkan.h>
#include <wlr/render/vulkan.h>
#include <wlr/render/allocator.h>
#include <wlr/render/drm_format_set.h>
#include <wlr/util/addon.h>
#include <drm_fourcc.h>

struct vk_render_format {
    struct wl_list link;
    VkFormat format;
    VkRenderPass pass;
};
struct vk_layout {
    struct wl_list link;
    VkFormat yuv;
    enum wlr_color_encoding encoding;
    enum wlr_color_range range;
    bool nearest;
    VkSamplerYcbcrConversion conversion;
    VkSampler sampler;
    VkDescriptorSetLayout textures;
    VkPipelineLayout layout;
};
struct vk_pipeline {
    struct wl_list link;
    struct vk_render_format *format;
    struct vk_layout *layout;
    enum shader_family family;
    unsigned flags;
    bool blend;
    VkPipeline pipeline;
};
struct vk_device {
    struct owned_vk *owned;
    struct wlr_renderer *renderer;
    bool lost;
    struct wlr_allocator *allocator;
    struct wl_event_loop *loop;
    VkDevice dev;
    VkPhysicalDevice physical;
    VkQueue queue;
    uint32_t family;
    VkPhysicalDeviceMemoryProperties memory;
    VkDeviceSize ubo_alignment;
    VkExtent2D max_target_extent;
    PFN_vkGetMemoryFdPropertiesKHR fd_properties;
    PFN_vkImportSemaphoreFdKHR import_sync;
    PFN_vkGetSemaphoreFdKHR export_sync;
    VkDescriptorSetLayout uniforms;
    VkSampler nearest, linear;
    VkPipelineCache cache;
    int cache_dir;
    char cache_name[56];
    unsigned frame_count;
    struct wl_signal frame_available;
    struct wl_list spare_commands, spare_chunks;
    size_t spare_command_count;
    size_t spare_chunk_count;
    struct wlr_color_transform *identity;
    struct wlr_buffer *upload_target;
    uint64_t staged_pixels;
    unsigned staged_uploads;
    struct vk_image *dummy;
    struct wl_list formats, layouts, pipelines, targets, pending;
};
struct vk_image {
    struct vk_device *device;
    struct vk_image *video_copy, *chroma;
    VkFormat pixel_format;
    size_t refs;
    VkImage image;
    VkImageView view;
    VkFramebuffer framebuffer;
    VkDeviceMemory memory;
    struct vk_render_format *format;
    int width, height;
    bool external, initialized;
};
struct vk_import {
    struct wl_list link;
    struct wlr_addon addon;
    struct vk_image *image;
};
struct vk_frame_image {
    struct wl_list link;
    struct vk_image *image;
    bool initialize;
};
struct vk_staging {
    VkBuffer buffer;
    VkDeviceMemory memory;
    void *mapped;
    VkDeviceSize size;
};

struct vk_sample {
    struct vk_staging upload;
    struct wl_list link;
    struct wlr_texture *key, *owned;
    struct wlr_drm_syncobj_timeline *wait_timeline;
    uint64_t wait_point;
    struct scene_texture_ref *ref;
    struct wlr_buffer *buffer;
    VkImage image;
    VkImageView view;
    VkImageLayout layout;
    struct vk_layout *conversion;
    bool external, nearest;
    enum wlr_color_encoding encoding;
    enum wlr_color_range range;
};
struct vk_binding {
    VkImageView view;
    VkImageLayout layout;
    struct vk_layout *conversion;
    bool nearest;
};
struct vk_chunk {
    struct wl_list link;
    VkBuffer buffer;
    VkDeviceMemory memory;
    VkDeviceSize used, capacity;
    unsigned char *mapped;
    VkDescriptorPool pool;
    VkDescriptorSet uniforms;
    unsigned texture_sets;
};
struct vk_commands {
    struct wl_list link;
    VkCommandPool pool;
    VkCommandBuffer acquire, draws;
    VkFence fence;
    VkSemaphore complete;
};
enum { FRAME_TEXTURE_SET_CACHE_SIZE = 8 };
struct vk_texture_set {
    struct vk_binding bindings[2];
    struct vk_layout *layout;
    VkDescriptorSet set;
};
struct vk_frame {
    struct wl_list link;
    struct vk_device *device;
    struct wlr_buffer *buffer;
    struct vk_image *output, *target;
    int width, height;
    struct vk_commands *commands;
    struct wl_event_source *completion;
    int sync_fd;
    bool rendering, flush_uploads, transfer_complete;
    struct wl_list images, samples, chunks;
    struct wl_array waits;
    struct vk_binding bindings[2];
    struct vk_texture_set texture_sets[FRAME_TEXTURE_SET_CACHE_SIZE], *last_texture_set;
    unsigned next_texture_set;
    VkPipeline bound_pipeline;
};
bool vk_has_automatic_candidate(void);
struct scene_driver_policy vk_driver_policy(struct wlr_renderer *);
bool vk_cache_open(struct vk_device *, const VkPhysicalDeviceProperties *);
void vk_cache_close(struct vk_device *);
void vk_chunk_destroy(struct vk_device *, struct vk_chunk *);
bool vk_ok(struct vk_device *, VkResult result, const char *operation);
uint32_t vk_memory_type(struct vk_device *, uint32_t bits, VkMemoryPropertyFlags flags);
struct vk_render_format *vk_render_format(struct vk_device *, VkFormat);
struct vk_layout *vk_layout(struct vk_device *, VkFormat yuv, enum wlr_color_encoding, enum wlr_color_range,
                            bool nearest);
VkPipeline vk_pipeline(struct vk_device *, struct vk_render_format *, struct vk_layout *, const struct program *,
                       bool blend);
void vk_pipelines_finish(struct vk_device *);
VkFormat vk_drm_format(uint32_t);
bool vk_format_modifiers(struct vk_device *, VkFormat, VkDrmFormatModifierPropertiesListEXT *);
uint32_t vk_modifier_planes(const VkDrmFormatModifierPropertiesListEXT *, uint64_t, VkFormatFeatureFlags);
VkExternalMemoryFeatureFlags vk_external_features(struct vk_device *, VkFormat, uint64_t, VkImageUsageFlags, int, int);
bool vk_can_copy_video(struct vk_device *, VkFormat, int, int);
bool vk_attachment_backing(const struct wlr_dmabuf_attributes *);
struct wlr_buffer *vk_allocate_buffer(struct vk_device *, uint32_t format, int width, int height);
struct vk_image *vk_make_image(struct vk_device *, VkFormat, int, int, const struct wlr_dmabuf_attributes *);
struct vk_image *vk_output_image(struct vk_device *, struct wlr_buffer *);
void vk_image_unref(struct vk_image *);
struct vk_image *vk_upload_image(struct vk_device *, VkFormat, int, int);
struct vk_image *vk_sample_image(struct vk_device *, struct wlr_buffer *, struct wl_list *, VkImageUsageFlags);
void vk_imports_finish(struct wl_list *);
bool vk_target_size(struct vk_device *, struct rediwm_linear_target *, bool, int, int);
bool vk_keep_image(struct vk_frame *, struct vk_image *);
bool vk_target(struct vk_frame *, struct vk_image *, int, int);
bool vk_clear(struct vk_frame *, float);
bool vk_sample_target(struct vk_frame *, unsigned, struct vk_image *, bool);
bool vk_front_supported(struct wlr_texture *);
bool vk_sample_texture(struct vk_frame *, unsigned, struct wlr_texture *, const struct rediwm_buffer *,
                       struct wlr_drm_syncobj_timeline *, uint64_t, bool);
bool vk_wait_fd(struct vk_frame *, int fd);
void vk_barrier(VkCommandBuffer, VkImage, uint32_t from_family, uint32_t to_family, VkImageLayout from,
                VkImageLayout to, VkAccessFlags before, VkAccessFlags after);
struct wl_signal *vk_frame_busy(struct vk_device *);
struct vk_frame *vk_transfer_begin(struct vk_device *);
bool vk_transfer_finish(struct vk_frame *);
struct vk_frame *vk_frame_begin(struct vk_device *, struct wlr_buffer *);
bool vk_frame_submit(struct pass *);
bool vk_buffer_uploaded(void *, struct wlr_buffer *);
void vk_frame_destroy(struct vk_frame *);
void vk_commands_destroy(struct vk_device *, struct vk_commands *);
void vk_render_begin(struct vk_frame *);
void vk_render_end(struct vk_frame *);
bool vk_draw(struct pass *, const pixman_region32_t *, const float *, unsigned);
