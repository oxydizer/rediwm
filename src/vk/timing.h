#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
struct wlr_renderer;
struct vk_timer;
struct gpu_sample {
    uint64_t ns, generation;
};
enum { GPU_TIMER_SLOTS = 8 };
#ifdef REDIWM_HAS_VULKAN
#include <vulkan/vulkan_core.h>
struct vk_timer *scene_vk_timer_create(struct wlr_renderer *);
void scene_vk_timer_destroy(struct vk_timer *);
bool scene_vk_timer_begin(struct vk_timer *, uint64_t generation);
void scene_vk_timer_end(struct vk_timer *);
VkResult scene_vk_timer_submit(struct wlr_renderer *, VkQueue, const VkSubmitInfo *, VkFence);
size_t scene_vk_timer_collect(struct vk_timer *, uint64_t, struct gpu_sample *, uint64_t *);
#endif
