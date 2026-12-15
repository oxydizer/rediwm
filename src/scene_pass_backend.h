// Vulkan operations for the owned pass. The pass front owns program selection,
// uniform values, effect order, blend state and device-pixel scissors.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <wlr/render/pass.h>

struct wlr_allocator;
struct rediwm_scene_renderer;
struct wl_event_loop;
struct wlr_renderer;
struct vk_device;
struct vk_frame;
struct vk_image;
struct pass;
struct program;
struct rediwm_buffer;
struct rediwm_linear_target;
struct scene_driver_policy { bool automatic, hdr_cursor, prefer_xb30; };
struct scene_vk_backend {
    bool (*automatic_candidate)(void);
    struct scene_driver_policy (*policy)(struct wlr_renderer *);
    bool (*probe)(int drm_fd, struct wlr_allocator *);
    bool (*matches)(struct wlr_renderer *);
    struct vk_device *(*create)(struct rediwm_scene_renderer *, struct wlr_allocator *, struct wl_event_loop *);
    void (*destroy)(struct vk_device *);
    bool (*uploaded)(void *, struct wlr_buffer *);
    struct wlr_buffer *(*allocate)(struct vk_device *, uint32_t, int, int);
    bool (*linear)(struct vk_device *);
    bool (*size)(struct vk_device *, struct rediwm_linear_target *, bool, int, int);
    void (*release)(struct vk_image *);
    struct wl_signal *(*busy)(struct vk_device *);
    struct vk_frame *(*begin)(struct vk_device *, struct wlr_buffer *);
    bool (*submit)(struct pass *);
    bool (*target)(struct vk_frame *, struct vk_image *, int, int);
    bool (*clear)(struct vk_frame *, float);
    void (*reset_samples)(struct vk_frame *);
    bool (*sample)(struct vk_frame *, unsigned, struct vk_image *, bool);
    bool (*texture)(struct vk_frame *, unsigned, struct wlr_texture *, const struct rediwm_buffer *,
        struct wlr_drm_syncobj_timeline *, uint64_t, bool);
    bool (*supports_front)(struct wlr_texture *);
    bool (*has_alpha)(struct wlr_texture *);
    bool (*draw)(struct pass *, const pixman_region32_t *, const float *, unsigned);
};
extern const struct scene_vk_backend scene_vk;
