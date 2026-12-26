// Queue ownership, explicit/implicit fences, and retirement on the Wayland
// event loop. The last frame's buffers are released even if the desktop idles.
#include "owned.h"
#include "timing.h"
#include <poll.h>
#include "../scene_texture_ref.h"
#include "../scene_dmabuf.h"

// Shared by display and capture passes. Internal work for a pass already
// recording can finish, even if it reaches this limit before submission.
enum { MAX_FRAMES_IN_FLIGHT = 32, MAX_SPARE_COMMAND_BATCHES = 3, MAX_SPARE_UPLOAD_CHUNKS = 3 };

void vk_barrier(VkCommandBuffer command_buffer, VkImage image, uint32_t from_family, uint32_t to_family, VkImageLayout from,
                VkImageLayout to, VkAccessFlags before, VkAccessFlags after) {
    const VkImageMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                                          .srcAccessMask = before,
                                          .dstAccessMask = after,
                                          .oldLayout = from,
                                          .newLayout = to,
                                          .srcQueueFamilyIndex = from_family,
                                          .dstQueueFamilyIndex = to_family,
                                          .image = image,
                                          .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    vkCmdPipelineBarrier(command_buffer, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0,
                         NULL, 1, &barrier);
}

bool vk_keep_image(struct vk_frame *frame, struct vk_image *image) {
    struct vk_frame_image *entry;
    wl_list_for_each(entry, &frame->images, link) if (entry->image == image) return true;
    entry = calloc(1, sizeof(*entry));
    if (!entry) return false;
    entry->image = image;
    image->refs++;
    entry->initialize = !image->external && !image->initialized;
    wl_list_insert(&frame->images, &entry->link);
    return true;
}

bool vk_wait_fd(struct vk_frame *frame, int fd) {
    if (fd < 0) return false;
    struct pollfd ready = {.fd = fd, .events = POLLIN};
    if (poll(&ready, 1, 0) == 1 && ready.revents == POLLIN) {
        close(fd);
        return true;
    }
    VkSemaphore *semaphore = wl_array_add(&frame->waits, sizeof(*semaphore));
    if (!semaphore) {
        close(fd);
        return false;
    }
    *semaphore = VK_NULL_HANDLE;
    if (!vk_ok(frame->device,
               vkCreateSemaphore(frame->device->dev,
                                 &(VkSemaphoreCreateInfo){.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO}, NULL,
                                 semaphore),
               "create acquire semaphore") ||
        !vk_ok(frame->device,
               frame->device->import_sync(
                   frame->device->dev,
                   &(VkImportSemaphoreFdInfoKHR){.sType = VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,
                                                 .semaphore = *semaphore,
                                                 .flags = VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,
                                                 .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
                                                 .fd = fd}),
               "import acquire fence")) {
        close(fd);
        return false;
    }
    return true;
}

void vk_commands_destroy(struct vk_device *device, struct vk_commands *batch) {
    wl_list_remove(&batch->link);
    vkDestroyCommandPool(device->dev, batch->pool, NULL);
    vkDestroySemaphore(device->dev, batch->complete, NULL);
    vkDestroyFence(device->dev, batch->fence, NULL);
    free(batch);
}

static struct vk_commands *take_commands(struct vk_device *device) {
    struct vk_commands *batch;
    if (!wl_list_empty(&device->spare_commands)) {
        batch = wl_container_of(device->spare_commands.next, batch, link);
        wl_list_remove(&batch->link);
        wl_list_init(&batch->link);
        device->spare_command_count--;
        return batch;
    }
    batch = calloc(1, sizeof(*batch));
    if (!batch) return NULL;
    wl_list_init(&batch->link);
    VkCommandBuffer commands[2];
    const VkExportSemaphoreCreateInfo export = {.sType = VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,
                                                .handleTypes = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT};
    if (!vk_ok(device,
               vkCreateCommandPool(device->dev,
                                   &(VkCommandPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                                              .queueFamilyIndex = device->family,
                                                              .flags = VK_COMMAND_POOL_CREATE_TRANSIENT_BIT},
                                   NULL, &batch->pool),
               "create frame command pool") ||
        !vk_ok(device,
               vkAllocateCommandBuffers(
                   device->dev,
                   &(VkCommandBufferAllocateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                                  .commandPool = batch->pool,
                                                  .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                                  .commandBufferCount = 2},
                   commands),
               "allocate frame commands") ||
        !vk_ok(device,
               vkCreateSemaphore(
                   device->dev,
                   &(VkSemaphoreCreateInfo){.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &export},
                   NULL, &batch->complete),
               "create release semaphore") ||
        !vk_ok(device,
               vkCreateFence(device->dev, &(VkFenceCreateInfo){.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO}, NULL,
                             &batch->fence),
               "create frame fence")) {
        vk_commands_destroy(device, batch);
        return NULL;
    }
    batch->acquire = commands[0];
    batch->draws = commands[1];
    return batch;
}

void vk_frame_destroy(struct vk_frame *frame) {
    if (!frame) return;
    wl_list_remove(&frame->link);
    if (frame->completion) wl_event_source_remove(frame->completion);
    if (frame->sync_fd >= 0) close(frame->sync_fd);
    VkDevice dev = frame->device->dev;
    struct vk_commands *commands = frame->commands;
    if (commands) {
        // Exporting a SYNC_FD consumes the semaphore payload. Reuse it only
        // after successful export and fence completion. Synchronous copies
        // never signal the semaphore and can reuse the same pool.
        if ((frame->sync_fd >= 0 || frame->transfer_complete) && frame->device->loop &&
            frame->device->spare_command_count < MAX_SPARE_COMMAND_BATCHES &&
            vkResetFences(dev, 1, &commands->fence) == VK_SUCCESS &&
            vkResetCommandPool(dev, commands->pool, 0) == VK_SUCCESS) {
            wl_list_insert(&frame->device->spare_commands, &commands->link);
            frame->device->spare_command_count++;
        } else
            vk_commands_destroy(frame->device, commands);
    }
    struct vk_chunk *chunk, *next_chunk;
    wl_list_for_each_safe(chunk, next_chunk, &frame->chunks, link) {
        if (chunk->mapped && chunk->pool && frame->device->spare_chunk_count < MAX_SPARE_UPLOAD_CHUNKS &&
            vkResetDescriptorPool(dev, chunk->pool, 0) == VK_SUCCESS) {
            wl_list_remove(&chunk->link);
            wl_list_insert(&frame->device->spare_chunks, &chunk->link);
            frame->device->spare_chunk_count++;
        } else
            vk_chunk_destroy(frame->device, chunk);
    }
    struct vk_sample *sample, *next_sample;
    wl_list_for_each_safe(sample, next_sample, &frame->samples, link) {
        wl_list_remove(&sample->link);
        vkDestroyImageView(dev, sample->view, NULL);
        vk_stage_finish(frame->device, &sample->upload);
        if (sample->owned) wlr_texture_destroy(sample->owned);
        if (sample->buffer) wlr_buffer_unlock(sample->buffer);
        wlr_drm_syncobj_timeline_unref(sample->wait_timeline);
        scene_texture_unref(sample->ref);
        free(sample);
    }
    struct vk_frame_image *image, *next_image;
    wl_list_for_each_safe(image, next_image, &frame->images, link) {
        wl_list_remove(&image->link);
        vk_image_unref(image->image);
        free(image);
    }
    VkSemaphore *wait;
    wl_array_for_each(wait, &frame->waits) vkDestroySemaphore(dev, *wait, NULL);
    wl_array_release(&frame->waits);
    if (frame->buffer) wlr_buffer_unlock(frame->buffer);
    struct vk_device *device = frame->device;
    free(frame);
    if (device->frame_count-- == MAX_FRAMES_IN_FLIGHT)
        wl_signal_emit_mutable(&device->frame_available, NULL);
}

static int completed(int fd, uint32_t mask, void *data) {
    (void)fd;
    (void)mask;
    struct vk_frame *frame = data;
    // The exported semaphore becomes readable on GPU completion. A fence
    // also covers completion of the queue submission containing that signal.
    vk_ok(frame->device, vkWaitForFences(frame->device->dev, 1, &frame->commands->fence, VK_TRUE, UINT64_MAX),
          "complete frame");
    vk_frame_destroy(frame);
    return 0;
}

static void reap_completed(struct vk_device *device) {
    struct vk_frame *frame, *next;
    wl_list_for_each_safe(frame, next, &device->pending, link) {
        VkResult status = vkGetFenceStatus(device->dev, frame->commands->fence);
        if (status == VK_SUCCESS) vk_frame_destroy(frame);
        else if (status != VK_NOT_READY) {
            vk_ok(device, status, "check frame fence");
            return;
        }
    }
}

struct wl_signal *vk_frame_busy(struct vk_device *device) {
    if (device->frame_count >= MAX_FRAMES_IN_FLIGHT) reap_completed(device);
    return device->frame_count >= MAX_FRAMES_IN_FLIGHT ? &device->frame_available : NULL;
}

// Transfers use the same command pools, semaphore imports and fence lifetime
// as rendering, including when no output or scene has been configured yet.
struct vk_frame *vk_transfer_begin(struct vk_device *device) {
    if (device->lost) return NULL;
    struct vk_frame *frame = calloc(1, sizeof(*frame));
    if (!frame) return NULL;
    device->frame_count++;
    frame->device = device;
    frame->sync_fd = -1;
    wl_list_init(&frame->link);
    wl_list_init(&frame->images);
    wl_list_init(&frame->samples);
    wl_list_init(&frame->chunks);
    wl_array_init(&frame->waits);
    frame->commands = take_commands(device);
    if (!frame->commands) goto fail;
    const VkCommandBufferBeginInfo start = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                            .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    if (!vk_ok(frame->device, vkBeginCommandBuffer(frame->commands->acquire, &start), "begin acquire commands") ||
        !vk_ok(frame->device, vkBeginCommandBuffer(frame->commands->draws, &start), "begin drawing commands"))
        goto fail;
    return frame;
fail:
    vk_frame_destroy(frame);
    return NULL;
}

struct vk_frame *vk_frame_begin(struct vk_device *device, struct wlr_buffer *buffer) {
    // Offscreen callers can submit again before the event loop has dispatched.
    reap_completed(device);
    struct vk_frame *frame = vk_transfer_begin(device);
    if (!frame) return NULL;
    frame->buffer = wlr_buffer_lock(buffer);
    frame->output = vk_output_image(device, buffer);
    if (!frame->output || !vk_keep_image(frame, frame->output) || !vk_keep_image(frame, device->dummy)) goto fail;
    struct wlr_dmabuf_attributes dma;
    if (!wlr_buffer_get_dmabuf(buffer, &dma)) goto fail;
    for (int i = 0; i < dma.n_planes; i++)
        if (!vk_wait_fd(frame, dmabuf_export_fence(dma.fd[i], true))) goto fail;
    if (!device->dummy->initialized && (!vk_target(frame, device->dummy, 1, 1) || !vk_clear(frame, 0))) goto fail;
    if (!vk_target(frame, frame->output, buffer->width, buffer->height)) goto fail;
    return frame;
fail:
    vk_frame_destroy(frame);
    return NULL;
}

void vk_render_end(struct vk_frame *frame) {
    if (frame->rendering) vkCmdEndRenderPass(frame->commands->draws);
    frame->rendering = false;
}
bool vk_target(struct vk_frame *frame, struct vk_image *image, int width, int height) {
    if (!image) image = frame->output;
    if (!vk_keep_image(frame, image) || width < 1 || height < 1 || width > image->width || height > image->height)
        return false;
    vk_render_end(frame);
    frame->target = image;
    frame->width = width;
    frame->height = height;
    return true;
}
void vk_render_begin(struct vk_frame *frame) {
    if (!frame->rendering) {
        struct vk_image *target = frame->target;
        vkCmdBeginRenderPass(frame->commands->draws,
                             &(VkRenderPassBeginInfo){.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                                      .renderPass = target->format->pass,
                                                      .framebuffer = target->framebuffer,
                                                      .renderArea = {{0, 0}, {frame->width, frame->height}}},
                             VK_SUBPASS_CONTENTS_INLINE);
        frame->rendering = true;
    }
}
bool vk_clear(struct vk_frame *frame, float alpha) {
    vk_render_begin(frame);
    vkCmdClearAttachments(
        frame->commands->draws, 1,
        &(VkClearAttachment){.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .clearValue.color.float32 = {0, 0, 0, alpha}},
        1, &(VkClearRect){.rect = {{0, 0}, {frame->width, frame->height}}, .layerCount = 1});
    return true;
}

static bool first_use(const struct vk_frame *frame, const struct vk_sample *sample) {
    const struct vk_sample *other;
    wl_list_for_each(other, &frame->samples, link) {
        if (other == sample) return true;
        if (other->image == sample->image) return false;
    }
    return false;
}

// Copy separate plane objects or the two planes of an unfilterable P010
// image. P010's high bits survive the copy to 16-bit components. All draws
// using this source share one copy and the ordinary YCbCr sampler.
static void copy_video(VkCommandBuffer commands, struct vk_image *source) {
    uint32_t family = source->device->family;
    VkImage dest = source->video_copy->image;
    vk_barrier(commands, dest, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, VK_IMAGE_LAYOUT_UNDEFINED,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, VK_ACCESS_TRANSFER_WRITE_BIT);
    for (unsigned i = 0; i < 2; i++) {
        VkImage src = i && source->chroma ? source->chroma->image : source->image;
        if (!i || source->chroma)
            vk_barrier(commands, src, VK_QUEUE_FAMILY_FOREIGN_EXT, family, VK_IMAGE_LAYOUT_GENERAL,
                VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, 0, VK_ACCESS_TRANSFER_READ_BIT);
        VkImageAspectFlags plane = VK_IMAGE_ASPECT_PLANE_0_BIT << i;
        const VkImageCopy copy = {
            .srcSubresource = {source->chroma ? VK_IMAGE_ASPECT_COLOR_BIT : plane, 0, 0, 1},
            .dstSubresource = {plane, 0, 0, 1},
            .extent = {source->width >> i, source->height >> i, 1}};
        vkCmdCopyImage(commands, src, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            dest, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
        if (i || source->chroma)
            vk_barrier(commands, src, family, VK_QUEUE_FAMILY_FOREIGN_EXT, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_TRANSFER_READ_BIT, 0);
    }
    vk_barrier(commands, dest, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
}

static void frame_barriers(struct vk_frame *frame) {
    const struct vk_commands *commands = frame->commands;
    uint32_t family = frame->device->family;
    vk_barrier(commands->acquire, frame->output->image, VK_QUEUE_FAMILY_FOREIGN_EXT, family, VK_IMAGE_LAYOUT_GENERAL,
               VK_IMAGE_LAYOUT_GENERAL, 0,
               VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
    vk_barrier(commands->draws, frame->output->image, family, VK_QUEUE_FAMILY_FOREIGN_EXT, VK_IMAGE_LAYOUT_GENERAL,
               VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, 0);
    struct vk_frame_image *retained;
    wl_list_for_each(retained, &frame->images, link) if (retained->initialize)
        vk_barrier(commands->acquire, retained->image->image, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED,
                   VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL, 0,
                   VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT);
    struct vk_sample *sample;
    wl_list_for_each(sample, &frame->samples, link) {
        if (!sample->external && !frame->device->owned) continue;
        if (!first_use(frame, sample)) continue;
        if (frame->device->owned) {
            struct owned_vk_texture *texture = vk_owned_texture(sample->owned);
            if (!sample->external) {
                vk_record_upload(commands->acquire, texture);
                continue;
            }
            if (texture->image->video_copy) {
                copy_video(commands->acquire, texture->image);
                continue;
            }
        }
        vk_barrier(commands->acquire, sample->image, VK_QUEUE_FAMILY_FOREIGN_EXT, family, VK_IMAGE_LAYOUT_GENERAL,
                   sample->layout, 0, VK_ACCESS_SHADER_READ_BIT);
        vk_barrier(commands->draws, sample->image, family, VK_QUEUE_FAMILY_FOREIGN_EXT, sample->layout,
                   VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_SHADER_READ_BIT, 0);
    }
    const VkMemoryBarrier visible = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                                     .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
                                     .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT};
    vkCmdPipelineBarrier(commands->acquire, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0,
                         1, &visible, 0, NULL, 0, NULL);
}

static bool flush_uploads(struct vk_device *device) {
    struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(device->renderer, device->upload_target, NULL);
    if (!pass || !wlr_render_pass_submit(pass)) return false;
    device->staged_pixels = 0;
    device->staged_uploads = 0;
    return true;
}

bool vk_buffer_uploaded(void *data, struct wlr_buffer *buffer) {
    struct vk_device *device = data;
    struct wlr_dmabuf_attributes dma;
    if (wlr_buffer_get_dmabuf(buffer, &dma)) return false;
    // A hidden or unpaced client can keep uploading between output frames.
    // Count full buffers conservatively, including in-place damage updates.
    // Limit both staging space and the number of tiny deferred textures.
    const uint64_t max_staged_pixels = 16 * 1024 * 1024;
    const unsigned max_staged_uploads = 64;
    device->staged_pixels += (uint64_t)buffer->width * buffer->height;
    device->staged_uploads++;
    // A single large buffer can still be submitted by its ordinary display frame.
    if (device->staged_uploads > 1 && (device->staged_pixels >= max_staged_pixels || device->staged_uploads >= max_staged_uploads)) {
        if (!flush_uploads(device)) wlr_log(WLR_ERROR, "Failed to submit pending Vulkan buffer uploads");
    }
    return true;
}

static bool submit_commands(struct vk_frame *frame, bool signal) {
    const struct vk_commands *commands = frame->commands;
    struct vk_device *device = frame->device;
    if (!vk_ok(device, vkEndCommandBuffer(commands->draws), "end drawing") ||
        !vk_ok(device, vkEndCommandBuffer(commands->acquire), "end acquire"))
        return false;
    size_t count = frame->waits.size / sizeof(VkSemaphore);
    VkPipelineStageFlags *stages = count ? calloc(count, sizeof(*stages)) : NULL;
    if (!stages && count) return false;
    for (size_t i = 0; i < count; i++)
        stages[i] = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    bool ok =
        vk_ok(frame->device,
              scene_vk_timer_submit(device->renderer, device->queue,
                            &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                            .commandBufferCount = 2,
                                            .pCommandBuffers = (VkCommandBuffer[]){commands->acquire, commands->draws},
                                            .waitSemaphoreCount = count,
                                            .pWaitSemaphores = frame->waits.data,
                                            .pWaitDstStageMask = stages,
                                            .signalSemaphoreCount = signal ? 1 : 0,
                                            .pSignalSemaphores = &commands->complete},
                            commands->fence),
              "submit scene");
    free(stages);
    return ok;
}

bool vk_transfer_finish(struct vk_frame *frame) {
    frame->transfer_complete = submit_commands(frame, false) &&
        vk_ok(frame->device, vkWaitForFences(frame->device->dev, 1, &frame->commands->fence, VK_TRUE, UINT64_MAX),
              "complete texture transfer");
    return frame->transfer_complete;
}

bool vk_frame_submit(struct pass *pass) {
    struct vk_frame *frame = pass->vk;
    const struct vk_commands *commands = frame->commands;
    struct vk_device *device = frame->device;
    bool ok = !pass->failed;
    if (!ok) goto discard;
    if (frame->flush_uploads && !flush_uploads(device)) goto discard;
    vk_render_end(frame);
    frame_barriers(frame);
    if (!submit_commands(frame, true)) goto discard;
    if (device->owned) {
        struct vk_sample *sample;
        wl_list_for_each(sample, &frame->samples, link)
            if (!sample->external) vk_upload_submitted(vk_owned_texture(sample->owned), &sample->upload);
    }
    struct vk_frame_image *image;
    wl_list_for_each(image, &frame->images, link) image->image->initialized = true;
    ok = vk_ok(
        frame->device,
        device->export_sync(device->dev,
                            &(VkSemaphoreGetFdInfoKHR){.sType = VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,
                                                       .semaphore = commands->complete,
                                                       .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT},
                            &frame->sync_fd),
        "export frame fence");
    if (ok && frame->sync_fd >= 0) {
        ok = scene_dmabuf_publish_fence(frame->buffer, frame->sync_fd, true);
        struct vk_sample *sample;
        wl_list_for_each(sample, &frame->samples, link) if (sample->external && first_use(frame, sample)) ok =
            scene_dmabuf_publish_fence(sample->buffer, frame->sync_fd, false) && ok;
        if (pass->signal_timeline)
            ok = wlr_drm_syncobj_timeline_import_sync_file(pass->signal_timeline, pass->signal_point,
                                                           frame->sync_fd) &&
                 ok;
        if (ok)
            frame->completion =
                wl_event_loop_add_fd(device->loop, frame->sync_fd, WL_EVENT_READABLE, completed, frame);
    }
    if (frame->completion) {
        wl_list_insert(&device->pending, &frame->link);
        return true;
    }
    // No fd (already complete), or fence export/registration failed after
    // submit. Retire synchronously before callers can reuse the buffers.
    bool finished =
        vk_ok(frame->device, vkWaitForFences(device->dev, 1, &commands->fence, VK_TRUE, UINT64_MAX), "retire frame");
    if (finished && pass->signal_timeline && frame->sync_fd < 0)
        ok = wlr_drm_syncobj_timeline_signal(pass->signal_timeline, pass->signal_point) && ok;
    vk_frame_destroy(frame);
    return ok && finished;
discard:
    vk_frame_destroy(frame);
    return false;
}
