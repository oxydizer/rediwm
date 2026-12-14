// Timestamp pairs bracket all queue work for an output frame. Read completed
// pairs without stalling the compositor, including across stats generations.
#include "owned.h"
#include "timing.h"
#include <dlfcn.h>
#include <math.h>

typedef void (*set_prefix_hook_fn)(struct wlr_renderer *, VkCommandBuffer (*)(void *),
                                   void (*)(void *, VkResult), void *);

struct timestamp_pair {
    VkCommandBuffer start, end;
    VkFence complete;
    uint64_t generation;
    bool pending;
};
struct vk_timer {
    struct wlr_renderer *renderer;
    set_prefix_hook_fn set_prefix_hook;
    VkDevice device;
    VkQueue queue;
    VkQueryPool queries;
    VkCommandPool commands;
    uint64_t mask;
    double period;
    int active;
    bool started, failed;
    struct timestamp_pair slots[GPU_TIMER_SLOTS];
};

// The compositor thread owns the renderer, its queue and the timing scope.
static struct vk_timer *armed_timer;

static VkCommandBuffer prepare_prefix(void *data) {
    struct vk_timer *timer = data;
    if (timer != armed_timer || timer->started || timer->failed) return VK_NULL_HANDLE;
    return timer->slots[timer->active].start;
}

static void prefix_submitted(void *data, VkResult result) {
    struct vk_timer *timer = data;
    timer->started = result == VK_SUCCESS;
    if (result == VK_ERROR_DEVICE_LOST) timer->failed = true;
}

VkResult scene_vk_timer_submit(struct wlr_renderer *renderer, VkQueue queue, const VkSubmitInfo *scene, VkFence fence) {
    struct vk_timer *timer = armed_timer;
    if (!timer || timer->renderer != renderer || timer->queue != queue)
        return vkQueueSubmit(queue, 1, scene, fence);
    VkCommandBuffer prefix = prepare_prefix(timer);
    if (!prefix) return vkQueueSubmit(queue, 1, scene, fence);

    VkSubmitInfo submits[] = {{.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                .commandBufferCount = 1,
                                .pCommandBuffers = &prefix}, *scene};
    VkCommandBuffer commands[3] = {prefix};
    const bool join = scene->waitSemaphoreCount == 0 && scene->commandBufferCount == 2;
    if (join) {
        memcpy(commands + 1, scene->pCommandBuffers, scene->commandBufferCount * sizeof(*commands));
        submits[1].commandBufferCount++;
        submits[1].pCommandBuffers = commands;
    }
    VkResult result = vkQueueSubmit(queue, join ? 1 : 2, join ? submits + 1 : submits, fence);
    prefix_submitted(timer, result);
    return result;
}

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
    timer->renderer = renderer;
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
    if (!owner) timer->set_prefix_hook = (set_prefix_hook_fn)dlsym(RTLD_DEFAULT, "wlr_vk_renderer_set_submit_prefix_hook");
    if (timer->set_prefix_hook) timer->set_prefix_hook(renderer, prepare_prefix, prefix_submitted, timer);
    return timer;
fail:
    scene_vk_timer_destroy(timer);
    return NULL;
}
void scene_vk_timer_destroy(struct vk_timer *timer) {
    if (armed_timer == timer) armed_timer = NULL;
    if (timer->set_prefix_hook) timer->set_prefix_hook(timer->renderer, NULL, NULL, NULL);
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
    if (timer->failed || timer->active >= 0 || armed_timer) return false;
    for (int i = 0; i < GPU_TIMER_SLOTS; i++) {
        struct timestamp_pair *pair = &timer->slots[i];
        if (pair->pending) continue;
        if (timer->set_prefix_hook || vk_owner(timer->renderer)) {
            pair->generation = generation;
            timer->active = i;
            timer->started = false;
            armed_timer = timer;
            return true;
        }
        if (vkQueueSubmit(timer->queue, 1,
                          &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                          .commandBufferCount = 1,
                                          .pCommandBuffers = &pair->start},
                          VK_NULL_HANDLE) != VK_SUCCESS)
            return false;
        pair->generation = generation;
        timer->active = i;
        timer->started = true;
        return true;
    }
    return false;
}
void scene_vk_timer_end(struct vk_timer *timer) {
    if (timer->active < 0) return;
    struct timestamp_pair *pair = &timer->slots[timer->active];
    timer->active = -1;
    if (armed_timer == timer) armed_timer = NULL;
    if (!timer->started) return;
    // Output commit and capture can still submit on this queue after drawing.
    // Close the interval here, with a fence that covers both markers.
    pair->pending = vkQueueSubmit(timer->queue, 1,
                                  &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                                  .commandBufferCount = 1,
                                                  .pCommandBuffers = &pair->end},
                                  pair->complete) == VK_SUCCESS;
    timer->failed = !pair->pending;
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
