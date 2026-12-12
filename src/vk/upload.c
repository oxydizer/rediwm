// The compositor thread copies shm damage immediately. The next submission
// that samples the texture records the transfer before its drawing commands.
// No busy shm mapping or unseen upload queue survives a replaced texture.
#include "owned.h"

void vk_stage_finish(struct vk_device *device, struct vk_staging *stage) {
    if (!stage->buffer) return;
    if (stage->mapped) vkUnmapMemory(device->dev, stage->memory);
    vkDestroyBuffer(device->dev, stage->buffer, NULL);
    vkFreeMemory(device->dev, stage->memory, NULL);
    *stage = (struct vk_staging){0};
}

bool vk_stage_create(struct vk_device *device, struct vk_staging *stage, VkDeviceSize size, bool read) {
    if (size <= stage->size) return true;
    vk_stage_finish(device, stage);
    const VkBufferCreateInfo info = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size,
        .usage = read ? VK_BUFFER_USAGE_TRANSFER_DST_BIT : VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
    if (!vk_ok(device, vkCreateBuffer(device->dev, &info, NULL, &stage->buffer), "create staging buffer"))
        return false;
    VkMemoryRequirements requirements;
    vkGetBufferMemoryRequirements(device->dev, stage->buffer, &requirements);
    const VkMemoryPropertyFlags visible = VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
    uint32_t type = vk_memory_type(device, requirements.memoryTypeBits, visible | (read ? VK_MEMORY_PROPERTY_HOST_CACHED_BIT : 0));
    if (read && type == UINT32_MAX) type = vk_memory_type(device, requirements.memoryTypeBits, visible);
    const VkMemoryAllocateInfo allocation = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = requirements.size, .memoryTypeIndex = type};
    if (type == UINT32_MAX ||
            !vk_ok(device, vkAllocateMemory(device->dev, &allocation, NULL, &stage->memory), "allocate staging memory") ||
            !vk_ok(device, vkBindBufferMemory(device->dev, stage->buffer, stage->memory, 0), "bind staging memory") ||
            !vk_ok(device, vkMapMemory(device->dev, stage->memory, 0, size, 0, &stage->mapped), "map staging memory")) {
        vk_stage_finish(device, stage);
        return false;
    }
    stage->size = size;
    return true;
}

static const struct wlr_texture_impl texture_impl;

struct owned_vk_texture *vk_owned_texture(struct wlr_texture *base) {
    if (!base || base->impl != &texture_impl) return NULL;
    struct owned_vk_texture *texture = wl_container_of(base, texture, base);
    return texture;
}

static void destroy_texture(struct wlr_texture *base) {
    struct owned_vk_texture *texture = vk_owned_texture(base);
    if (--texture->refs) return;
    wl_list_remove(&texture->link);
    pixman_region32_fini(&texture->damage);
    vk_stage_finish(&vk_owner(base->renderer)->gpu, &texture->upload);
    vk_image_unref(texture->image);
    if (texture->source) wlr_buffer_unlock(texture->source);
    free(texture);
}

void vk_owned_textures_finish(struct owned_vk *owner) {
    while (!wl_list_empty(&owner->textures)) {
        struct owned_vk_texture *texture = wl_container_of(owner->textures.next, texture, link);
        assert(texture->refs == 1);
        destroy_texture(&texture->base);
    }
    vk_imports_finish(&owner->imports);
    vk_stage_finish(&owner->gpu, &owner->readback);
}

static bool copy_damage(struct owned_vk_texture *texture, const void *data, uint32_t fourcc, size_t stride,
        const pixman_region32_t *damage) {
    struct owned_vk *owner = vk_owner(texture->base.renderer);
    const uint32_t width = texture->base.width, height = texture->base.height;
    if (!data || !wlr_drm_format_set_get(&owner->shm, fourcc)) return false;
    const struct vk_pixels *pixels = vk_pixels(fourcc);
    if (!pixels || !pixels->bytes || (texture->pixels && texture->pixels != pixels)) return false;
    const size_t row = (size_t)width * pixels->bytes;
    if (stride < row || stride > SIZE_MAX / height) return false;
    if (!texture->image) {
        texture->pixels = pixels;
        texture->image = vk_upload_image(&owner->gpu, pixels->format, width, height);
        if (!texture->image) return false;
    }
    pixman_region32_t clipped;
    pixman_region32_init_rect(&clipped, 0, 0, width, height);
    bool ok = !damage || pixman_region32_intersect(&clipped, &clipped, damage);
    if (!ok || !pixman_region32_not_empty(&clipped)) goto done;
    if (!vk_stage_create(&owner->gpu, &texture->upload, row * height, false) ||
            !pixman_region32_union(&texture->damage, &texture->damage, &clipped)) {
        ok = false;
        goto done;
    }
    int count;
    const pixman_box32_t *boxes = pixman_region32_rectangles(&clipped, &count);
    for (int i = 0; i < count; i++) {
        const pixman_box32_t *box = &boxes[i];
        size_t offset = (size_t)box->x1 * pixels->bytes;
        size_t bytes = (size_t)(box->x2 - box->x1) * pixels->bytes;
        for (int y = box->y1; y < box->y2; y++)
            memcpy((uint8_t *)texture->upload.mapped + y * row + offset,
                (const uint8_t *)data + y * stride + offset, bytes);
    }
done:
    pixman_region32_fini(&clipped);
    return ok;
}

static bool update_texture(struct wlr_texture *base, struct wlr_buffer *buffer, const pixman_region32_t *damage) {
    struct owned_vk_texture *texture = vk_owned_texture(base);
    if (texture->source || texture->refs != 1 || buffer->width != (int)base->width ||
            buffer->height != (int)base->height) return false;
    void *data;
    size_t stride;
    uint32_t fourcc;
    if (!wlr_buffer_begin_data_ptr_access(buffer, WLR_BUFFER_DATA_PTR_ACCESS_READ, &data, &fourcc, &stride))
        return false;
    bool ok = copy_damage(texture, data, fourcc, stride, damage);
    wlr_buffer_end_data_ptr_access(buffer);
    return ok;
}

static const struct wlr_texture_impl texture_impl = {
    .update_from_buffer = update_texture,
    .read_pixels = vk_texture_read,
    .preferred_read_format = vk_preferred_format,
    .destroy = destroy_texture,
};

static bool import_texture(struct owned_vk_texture *texture, struct wlr_buffer *buffer,
        const struct wlr_dmabuf_attributes *dma) {
    struct owned_vk *owner = vk_owner(texture->base.renderer);
    if (dma->width != buffer->width || dma->height != buffer->height ||
            !wlr_drm_format_set_has(&owner->sample, dma->format, dma->modifier)) return false;
    texture->pixels = vk_pixels(dma->format);
    if (!texture->pixels || (!texture->pixels->bytes && (dma->width % 2 || dma->height % 2))) return false;
    texture->image = vk_sample_image(&owner->gpu, buffer, &owner->imports, vk_sample_usage(owner, texture->pixels, dma->modifier));
    if (!texture->image) return false;
    texture->source = wlr_buffer_lock(buffer);
    return true;
}

struct wlr_texture *vk_texture_from_buffer(struct wlr_renderer *renderer, struct wlr_buffer *buffer) {
    struct owned_vk *owner = vk_owner(renderer);
    if (owner->gpu.lost || buffer->width <= 0 || buffer->height <= 0 ||
            buffer->width > owner->display->max_size || buffer->height > owner->display->max_size) return NULL;
    struct owned_vk_texture *texture = calloc(1, sizeof(*texture));
    if (!texture) return NULL;
    wlr_texture_init(&texture->base, renderer, &texture_impl, buffer->width, buffer->height);
    wl_list_insert(&owner->textures, &texture->link);
    texture->refs = 1;
    pixman_region32_init(&texture->damage);
    struct wlr_dmabuf_attributes dma;
    bool ok = wlr_buffer_get_dmabuf(buffer, &dma) ?
        import_texture(texture, buffer, &dma) : update_texture(&texture->base, buffer, NULL);
    if (!ok) {
        destroy_texture(&texture->base);
        return NULL;
    }
    return &texture->base;
}

void vk_record_upload(VkCommandBuffer commands, struct owned_vk_texture *texture) {
    if (!pixman_region32_not_empty(&texture->damage)) return;
    const VkImage image = texture->image->image;
    const bool initialized = texture->image->initialized;
    vk_barrier(commands, image, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED,
        initialized ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, initialized ? VK_ACCESS_SHADER_READ_BIT : 0, VK_ACCESS_TRANSFER_WRITE_BIT);
    int count;
    const pixman_box32_t *boxes = pixman_region32_rectangles(&texture->damage, &count);
    for (int i = 0; i < count; i++) {
        const pixman_box32_t *box = &boxes[i];
        const VkBufferImageCopy copy = {
            .bufferOffset = ((size_t)box->y1 * texture->base.width + box->x1) * texture->pixels->bytes,
            .bufferRowLength = texture->base.width,
            .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
            .imageOffset = {box->x1, box->y1, 0}, .imageExtent = {box->x2 - box->x1, box->y2 - box->y1, 1}};
        vkCmdCopyBufferToImage(commands, texture->upload.buffer, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
    }
    vk_barrier(commands, image, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT);
}

// Keep dirty pixels for a retry if a pass is discarded before vkQueueSubmit.
// After submission the frame owns the staging buffer until its fence retires.
void vk_upload_submitted(struct owned_vk_texture *texture, struct vk_staging *submitted) {
    if (!texture->upload.buffer) return;
    if (submitted) {
        *submitted = texture->upload;
        texture->upload = (struct vk_staging){0};
    } else vk_stage_finish(texture->image->device, &texture->upload);
    texture->image->initialized = true;
    pixman_region32_clear(&texture->damage);
}
