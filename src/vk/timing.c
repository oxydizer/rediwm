// Timestamp pairs bracket all queue work for an output frame. Read completed
// pairs without stalling the compositor, including across stats generations.
#include "owned.h"
#include "timing.h"
#include <math.h>

struct timestamp_pair {
    VkCommandBuffer start, end;
    VkFence complete;
    uint64_t generation;
    bool pending;
};
struct vk_timer {
    VkDevice device;
    VkQueue queue;
    VkQueryPool queries;
    VkCommandPool commands;
    uint64_t mask;
    double period;
    int active;
    bool failed;
    struct timestamp_pair slots[GPU_TIMER_SLOTS];
};
struct vk_timer *scene_vk_timer_create(struct wlr_renderer *renderer) {
    struct owned_vk *owner = vk_owner(renderer);
    VkPhysicalDevice physical = owner ? owner->gpu.physical : wlr_vk_renderer_get_physical_device(renderer);
    const uint32_t family = owner ? owner->gpu.family : wlr_vk_renderer_get_queue_family(renderer);
    uint32_t count = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, NULL);
    if (family >= count) return NULL;
    VkQueueFamilyProperties *families = calloc(count, sizeof(*families));
    if (!families) return NULL;
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, families);
    const unsigned bits = families[family].timestampValidBits;
    free(families);
    if (!bits) return NULL;
    struct vk_timer *timer = calloc(1, sizeof(*timer));
    if (!timer) return NULL;
    timer->active = -1;
    timer->mask = UINT64_MAX >> (64 - bits);
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(physical, &properties);
    timer->period = properties.limits.timestampPeriod;
    timer->device = owner ? owner->gpu.dev : wlr_vk_renderer_get_device(renderer);
    vkGetDeviceQueue(timer->device, family, 0, &timer->queue);
    if (vkCreateQueryPool(timer->device,
                          &(VkQueryPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                                   .queryType = VK_QUERY_TYPE_TIMESTAMP,
                                                   .queryCount = 2 * GPU_TIMER_SLOTS},
                          NULL, &timer->queries) != VK_SUCCESS ||
        vkCreateCommandPool(timer->device,
                            &(VkCommandPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                                       .queueFamilyIndex = family},
                            NULL, &timer->commands) != VK_SUCCESS)
        goto fail;
    for (unsigned i = 0; i < GPU_TIMER_SLOTS; i++) {
        VkCommandBuffer cmd[2];
        if (vkAllocateCommandBuffers(
                timer->device,
                &(VkCommandBufferAllocateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                               .commandPool = timer->commands,
                                               .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                               .commandBufferCount = 2},
                cmd) != VK_SUCCESS)
            goto fail;
        timer->slots[i].start = cmd[0];
        timer->slots[i].end = cmd[1];
        for (unsigned j = 0; j < 2; j++) {
            if (vkBeginCommandBuffer(
                    cmd[j], &(VkCommandBufferBeginInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}) !=
                VK_SUCCESS)
                goto fail;
            if (!j) vkCmdResetQueryPool(cmd[j], timer->queries, i * 2, 2);
            vkCmdWriteTimestamp(cmd[j],
                                j ? VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT : VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                                timer->queries, i * 2 + j);
            if (vkEndCommandBuffer(cmd[j]) != VK_SUCCESS) goto fail;
        }
        if (vkCreateFence(timer->device, &(VkFenceCreateInfo){.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO}, NULL,
                          &timer->slots[i].complete) != VK_SUCCESS)
            goto fail;
    }
    return timer;
fail:
    scene_vk_timer_destroy(timer);
    return NULL;
}
void scene_vk_timer_destroy(struct vk_timer *timer) {
    if (timer->active >= 0 || timer->failed) vkQueueWaitIdle(timer->queue);
    for (unsigned i = 0; i < GPU_TIMER_SLOTS; i++) {
        if (timer->slots[i].pending)
            vkWaitForFences(timer->device, 1, &timer->slots[i].complete, VK_TRUE, UINT64_MAX);
        vkDestroyFence(timer->device, timer->slots[i].complete, NULL);
    }
    vkDestroyCommandPool(timer->device, timer->commands, NULL);
    vkDestroyQueryPool(timer->device, timer->queries, NULL);
    free(timer);
}
bool scene_vk_timer_begin(struct vk_timer *timer, uint64_t generation) {
    if (timer->failed || timer->active >= 0) return false;
    for (int i = 0; i < GPU_TIMER_SLOTS; i++) {
        struct timestamp_pair *pair = &timer->slots[i];
        if (pair->pending) continue;
        if (vkQueueSubmit(timer->queue, 1,
                          &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                          .commandBufferCount = 1,
                                          .pCommandBuffers = &pair->start},
                          VK_NULL_HANDLE) != VK_SUCCESS)
            return false;
        pair->generation = generation;
        timer->active = i;
        return true;
    }
    return false;
}
void scene_vk_timer_end(struct vk_timer *timer) {
    if (timer->active < 0) return;
    struct timestamp_pair *pair = &timer->slots[timer->active];
    pair->pending = vkQueueSubmit(timer->queue, 1,
                                  &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                                  .commandBufferCount = 1,
                                                  .pCommandBuffers = &pair->end},
                                  pair->complete) == VK_SUCCESS;
    timer->failed = !pair->pending;
    timer->active = -1;
}
size_t scene_vk_timer_collect(struct vk_timer *timer, uint64_t generation, struct gpu_sample *samples,
                              uint64_t *dropped) {
    size_t n = 0;
    for (unsigned i = 0; i < GPU_TIMER_SLOTS; i++) {
        struct timestamp_pair *pair = &timer->slots[i];
        if (!pair->pending || vkGetFenceStatus(timer->device, pair->complete) != VK_SUCCESS) continue;
        uint64_t stamps[2];
        VkResult result = vkGetQueryPoolResults(timer->device, timer->queries, i * 2, 2, sizeof(stamps), stamps,
                                                sizeof(stamps[0]), VK_QUERY_RESULT_64_BIT);
        if (pair->generation == generation) {
            double ns = result == VK_SUCCESS ? ((stamps[1] - stamps[0]) & timer->mask) * timer->period : 0;
            if (ns > 0 && ns < (double)UINT64_MAX)
                samples[n++] = (struct gpu_sample){(uint64_t)ns, generation};
            else
                ++*dropped;
        }
        if (vkResetFences(timer->device, 1, &pair->complete) != VK_SUCCESS) timer->failed = true;
        pair->pending = false;
    }
    return n;
}
