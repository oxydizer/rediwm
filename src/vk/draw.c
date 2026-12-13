// Frame-owned mapped uploads. All offsets satisfy the device's dynamic UBO
// alignment, and all descriptors and uploaded bytes live until its fence.
#include "internal.h"

enum { CHUNK_BYTES = 256 * 1024, CHUNK_SETS = 256 };

void vk_chunk_destroy(struct vk_device *device, struct vk_chunk *chunk) {
    VkDevice dev = device->dev;
    wl_list_remove(&chunk->link);
    vkDestroyDescriptorPool(dev, chunk->pool, NULL);
    if (chunk->mapped) vkUnmapMemory(dev, chunk->memory);
    vkDestroyBuffer(dev, chunk->buffer, NULL);
    vkFreeMemory(dev, chunk->memory, NULL);
    free(chunk);
}

static struct vk_chunk *new_chunk(struct vk_frame *frame, size_t minimum) {
    struct vk_device *device = frame->device;
    struct vk_chunk *chunk;
    wl_list_for_each(chunk, &device->spare_chunks, link) {
        if (chunk->capacity < minimum) continue;
        wl_list_remove(&chunk->link);
        wl_list_insert(&frame->chunks, &chunk->link);
        device->spare_chunk_count--;
        chunk->used = sizeof(positions);
        chunk->texture_sets = 0;
        goto descriptors;
    }
    chunk = calloc(1, sizeof(*chunk));
    if (!chunk) return NULL;
    wl_list_insert(&frame->chunks, &chunk->link);
    chunk->capacity = minimum > CHUNK_BYTES ? minimum : CHUNK_BYTES;
    VkMemoryRequirements req;
    if (!vk_ok(device,
               vkCreateBuffer(device->dev,
                              &(VkBufferCreateInfo){.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                                                    .size = chunk->capacity,
                                                    .usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
                                                             VK_BUFFER_USAGE_VERTEX_BUFFER_BIT,
                                                    .sharingMode = VK_SHARING_MODE_EXCLUSIVE},
                              NULL, &chunk->buffer),
               "create draw buffer"))
        return NULL;
    vkGetBufferMemoryRequirements(device->dev, chunk->buffer, &req);
    uint32_t type = vk_memory_type(device, req.memoryTypeBits,
                                   VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    if (type == UINT32_MAX ||
        !vk_ok(device,
               vkAllocateMemory(device->dev,
                                &(VkMemoryAllocateInfo){.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                                        .allocationSize = req.size,
                                                        .memoryTypeIndex = type},
                                NULL, &chunk->memory),
               "allocate draw buffer") ||
        !vk_ok(device, vkBindBufferMemory(device->dev, chunk->buffer, chunk->memory, 0), "bind draw buffer") ||
        !vk_ok(device, vkMapMemory(device->dev, chunk->memory, 0, VK_WHOLE_SIZE, 0, (void **)&chunk->mapped),
               "map draw buffer"))
        return NULL;
    // Multi-planar immutable samplers can consume one descriptor per plane.
    const VkDescriptorPoolSize sizes[] = {{VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, CHUNK_SETS * 5},
                                          {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 1}};
    if (!vk_ok(device,
               vkCreateDescriptorPool(
                   device->dev,
                   &(VkDescriptorPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                                                 .maxSets = CHUNK_SETS + 1,
                                                 .poolSizeCount = 2,
                                                 .pPoolSizes = sizes},
                   NULL, &chunk->pool),
               "create draw descriptors"))
        return NULL;
descriptors:
    memcpy(chunk->mapped, positions, sizeof(positions));
    chunk->used = sizeof(positions);
    if (!vk_ok(device,
               vkAllocateDescriptorSets(
                   device->dev,
                   &(VkDescriptorSetAllocateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                                  .descriptorPool = chunk->pool,
                                                  .descriptorSetCount = 1,
                                                  .pSetLayouts = &device->uniforms},
                   &chunk->uniforms),
               "allocate uniform descriptor"))
        return NULL;
    vkUpdateDescriptorSets(
        device->dev, 1,
        &(VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                .dstSet = chunk->uniforms,
                                .descriptorCount = 1,
                                .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC,
                                .pBufferInfo =
                                    &(VkDescriptorBufferInfo){chunk->buffer, 0, sizeof(union shader_params)}},
        0, NULL);
    return chunk;
}

static bool texture_set_matches(const struct vk_texture_set *cached, const struct vk_layout *layout,
                                const struct vk_binding bindings[2]) {
    if (!cached || cached->layout != layout) return false;
    for (unsigned i = 0; i < 2; i++) {
        const struct vk_binding *previous = &cached->bindings[i];
        if (bindings[i].view != previous->view || bindings[i].layout != previous->layout ||
            bindings[i].nearest != previous->nearest)
            return false;
    }
    return true;
}

bool vk_draw(struct pass *pass, const pixman_region32_t *clip, const float *vertices, unsigned count) {
    struct vk_frame *frame = pass->vk;
    struct vk_device *device = frame->device;
    struct program *program = pass->bound;
    struct wlr_box viewport = {0, 0, frame->width, frame->height}, box = viewport;
    if (clip && !pixman_region32_not_empty((pixman_region32_t *)clip)) return true;
    const struct vk_binding dummy = {device->dummy->view, VK_IMAGE_LAYOUT_GENERAL, NULL, false};
    struct vk_binding bindings[2] = {frame->bindings[0], frame->bindings[1]};
    for (unsigned i = 0; i < 2; i++)
        if (!bindings[i].view) bindings[i] = dummy;
    struct vk_layout *layout = bindings[0].conversion;
    if (!layout) layout = vk_layout(device, VK_FORMAT_UNDEFINED, 0, 0, false);
    if (!layout) return false;
    VkPipeline pipeline =
        vk_pipeline(device, frame->target->format, layout, program, pass->blend_mode != WLR_RENDER_BLEND_MODE_NONE);
    if (!pipeline) return false;
    const VkDeviceSize align = device->ubo_alignment;
    const size_t vertex_bytes = program->family == SHADER_RIBBON ? count * sizeof(float) * 4 : 0;
    struct vk_chunk *chunk =
        wl_list_empty(&frame->chunks) ? NULL : wl_container_of(frame->chunks.next, chunk, link);
    VkDeviceSize offset = chunk ? (chunk->used + align - 1) & ~(align - 1) : 0;
    const size_t bytes = sizeof(program->params) + vertex_bytes;
    if (!chunk || chunk->texture_sets == CHUNK_SETS || offset + bytes > chunk->capacity) {
        chunk = new_chunk(frame, bytes + align + sizeof(positions));
        if (!chunk) return false;
        offset = (chunk->used + align - 1) & ~(align - 1);
    }
    const VkDeviceSize vertex_offset = vertex_bytes ? offset + sizeof(program->params) : 0;
    memcpy(chunk->mapped + offset, &program->params, sizeof(program->params));
    if (vertex_bytes) memcpy(chunk->mapped + vertex_offset, vertices, vertex_bytes);
    chunk->used = offset + bytes;
    VkDescriptorSet sets[2] = {VK_NULL_HANDLE, chunk->uniforms};
    struct vk_texture_set *cached = frame->last_texture_set;
    if (!texture_set_matches(cached, layout, bindings)) {
        cached = NULL;
        for (unsigned i = 0; i < FRAME_TEXTURE_SET_CACHE_SIZE; i++) {
            if (!texture_set_matches(&frame->texture_sets[i], layout, bindings)) continue;
            cached = &frame->texture_sets[i];
            break;
        }
    }
    if (cached)
        sets[0] = cached->set;
    else {
        if (!vk_ok(device,
                   vkAllocateDescriptorSets(
                       device->dev,
                       &(VkDescriptorSetAllocateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                                      .descriptorPool = chunk->pool,
                                                      .descriptorSetCount = 1,
                                                      .pSetLayouts = &layout->textures},
                       &sets[0]),
                   "allocate textures"))
            return false;
        chunk->texture_sets++;
        VkDescriptorImageInfo info[2];
        VkWriteDescriptorSet writes[2];
        for (unsigned i = 0; i < 2; i++) {
            info[i] = (VkDescriptorImageInfo){bindings[i].nearest ? device->nearest : device->linear,
                                              bindings[i].view, bindings[i].layout};
            writes[i] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                               .dstSet = sets[0],
                                               .dstBinding = i,
                                               .descriptorCount = 1,
                                               .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                                               .pImageInfo = &info[i]};
        }
        vkUpdateDescriptorSets(device->dev, 2, writes, 0, NULL);
        // Eviction forgets the set. Its pool and image views stay live until frame retirement.
        cached = &frame->texture_sets[frame->next_texture_set];
        *cached = (struct vk_texture_set){.bindings = {bindings[0], bindings[1]}, .layout = layout, .set = sets[0]};
        frame->next_texture_set = (frame->next_texture_set + 1) % FRAME_TEXTURE_SET_CACHE_SIZE;
    }
    frame->last_texture_set = cached;
    vk_render_begin(frame);
    VkCommandBuffer draw_commands = frame->commands->draws;
    if (pipeline != frame->bound_pipeline) {
        vkCmdBindPipeline(draw_commands, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        frame->bound_pipeline = pipeline;
    }
    vkCmdSetViewport(draw_commands, 0, 1, &(VkViewport){0, 0, frame->width, frame->height, 0, 1});
    const uint32_t dynamic_offset = offset;
    vkCmdBindDescriptorSets(draw_commands, VK_PIPELINE_BIND_POINT_GRAPHICS, layout->layout, 0, 2, sets, 1,
                            &dynamic_offset);
    vkCmdBindVertexBuffers(draw_commands, 0, 1, &chunk->buffer, &vertex_offset);
    int scissor_count = 1;
    const pixman_box32_t *boxes = clip ? pixman_region32_rectangles((pixman_region32_t *)clip, &scissor_count) : NULL;
    for (int i = 0; i < scissor_count; i++) {
        if (boxes) {
            const struct wlr_box scissor = scene_pass_scissor(pass, boxes[i]);
            if (!wlr_box_intersection(&box, &viewport, &scissor)) continue;
        }
        vkCmdSetScissor(draw_commands, 0, 1, &(VkRect2D){{box.x, box.y}, {box.width, box.height}});
        vkCmdDraw(draw_commands, count, 1, 0, 0);
    }
    return true;
}
