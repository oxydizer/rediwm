// One view per texture/conversion per submission. Retain owned textures
// directly. A wlroots upload needs its client buffer or scene reference.
#include "owned.h"
#include "../node.h"
#include "../scene_texture_ref.h"
#include "../platform/dmabuf_sync.h"

static bool video_format(VkFormat format) {
    switch (format) {
    case VK_FORMAT_B8G8R8G8_422_UNORM:
    case VK_FORMAT_G8B8G8R8_422_UNORM:
    case VK_FORMAT_G8_B8R8_2PLANE_420_UNORM:
    case VK_FORMAT_G8_B8R8_2PLANE_422_UNORM:
    case VK_FORMAT_G8_B8_R8_3PLANE_420_UNORM:
    case VK_FORMAT_G8_B8_R8_3PLANE_422_UNORM:
    case VK_FORMAT_G8_B8_R8_3PLANE_444_UNORM:
    case VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16:
    case VK_FORMAT_G10X6_B10X6R10X6_2PLANE_422_UNORM_3PACK16:
    case VK_FORMAT_G12X4_B12X4R12X4_2PLANE_420_UNORM_3PACK16:
    case VK_FORMAT_G16_B16R16_2PLANE_420_UNORM:
    case VK_FORMAT_G10X6_B10X6_R10X6_3PLANE_444_UNORM_3PACK16:
        return true;
    default:
        return false;
    }
}

bool vk_front_supported(struct wlr_texture *texture) {
    struct owned_vk_texture *owned = vk_owned_texture(texture);
    if (owned) return owned->pixels->bytes != 0;
    if (!wlr_texture_is_vk(texture)) return false;
    struct wlr_vk_image_attribs attr;
    wlr_vk_texture_get_image_attribs(texture, &attr);
    return !video_format(attr.format);
}

// wlroots pass callbacks can supply only a texture (a software cursor, for
// example). Let wlroots retain and synchronize that source while copying it
// into a buffer we can lock until our independent submission completes.
static struct wlr_buffer *copy_texture(struct vk_frame *frame, struct wlr_texture *texture,
                                       enum wlr_color_encoding encoding, enum wlr_color_range range,
                                       struct wlr_drm_syncobj_timeline *timeline, uint64_t point) {
    // On ANV a 1x1 wlroots render attachment can read back transparent.
    // Duplicating the only texel along a singleton axis preserves sampling.
    int width = texture->width == 1 ? 2 : texture->width;
    int height = texture->height == 1 ? 2 : texture->height;
    struct wlr_vk_image_attribs attr;
    wlr_vk_texture_get_image_attribs(texture, &attr);
    uint32_t fourcc;
    switch (attr.format) {
    case VK_FORMAT_R16G16B16A16_SFLOAT:
        fourcc = DRM_FORMAT_ABGR16161616F;
        break;
    case VK_FORMAT_A2B10G10R10_UNORM_PACK32:
    case VK_FORMAT_A2R10G10B10_UNORM_PACK32:
    case VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16:
        fourcc = DRM_FORMAT_ABGR2101010;
        break;
    default:
        fourcc = DRM_FORMAT_ARGB8888;
        break;
    }
    struct wlr_buffer *copy = vk_allocate_buffer(frame->device, fourcc, width, height);
    if (!copy) return NULL;
    // 0.20's native Vulkan pass expects a dmabuf when processing a texture
    // with an explicit wait point. Order the copy on the same queue even for
    // texture-only shm callers, where wlroots has no backing dmabuf.
    if (timeline) {
        struct vk_frame *wait = vk_frame_begin(frame->device, frame->device->upload_target);
        if (!wait) {
            wlr_buffer_drop(copy);
            return NULL;
        }
        struct pass gate = {.vk = wait};
        gate.failed = !vk_wait_fd(wait, wlr_drm_syncobj_timeline_export_sync_file(timeline, point));
        if (!vk_frame_submit(&gate)) {
            wlr_buffer_drop(copy);
            return NULL;
        }
    }
    struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(
        frame->device->renderer, copy,
        &(struct wlr_buffer_pass_options){.color_transform = frame->device->identity});
    if (!pass) {
        wlr_buffer_drop(copy);
        return NULL;
    }
    wlr_render_pass_add_texture(
        pass, &(struct wlr_render_texture_options){.texture = texture,
                                                   .dst_box = {0, 0, width, height},
                                                   .filter_mode = WLR_SCALE_FILTER_NEAREST,
                                                   .blend_mode = WLR_RENDER_BLEND_MODE_NONE,
                                                   .color_encoding = encoding,
                                                   .color_range = range,
                                                   .transfer_function = WLR_COLOR_TRANSFER_FUNCTION_EXT_LINEAR});
    if (!wlr_render_pass_submit(pass)) {
        wlr_buffer_drop(copy);
        return NULL;
    }
    return copy;
}

bool vk_sample_texture(struct vk_frame *frame, unsigned unit, struct wlr_texture *texture,
                       const struct rediwm_buffer *node, struct wlr_drm_syncobj_timeline *timeline, uint64_t point,
                       bool nearest) {
    if (!texture || texture->renderer != frame->device->renderer) return false;
    struct owned_vk_texture *owned = vk_owned_texture(texture);
    if (!owned && !wlr_texture_is_vk(texture)) return false;
    enum wlr_color_encoding encoding = node ? node->color_encoding : WLR_COLOR_ENCODING_NONE;
    enum wlr_color_range range = node ? node->color_range : WLR_COLOR_RANGE_NONE;
    struct vk_sample *sample;
    wl_list_for_each(sample, &frame->samples, link) if (sample->key == texture && sample->encoding == encoding &&
                                                        sample->range == range && sample->nearest == nearest &&
                                                        sample->wait_timeline == timeline &&
                                                        sample->wait_point == point) goto bind;

    sample = calloc(1, sizeof(*sample));
    if (!sample) return false;
    wl_list_insert(&frame->samples, &sample->link);
    sample->key = texture;
    sample->wait_timeline = timeline ? wlr_drm_syncobj_timeline_ref(timeline) : NULL;
    sample->wait_point = point;
    sample->encoding = encoding;
    sample->range = range;
    sample->nearest = nearest;
    struct wlr_client_buffer *client = node && node->buffer ? wlr_client_buffer_get(node->buffer) : NULL;
    struct wlr_dmabuf_attributes dma;
    struct wlr_buffer *source = node ? node->buffer : NULL;
    if (client) source = client->source;
    struct wlr_buffer *copy = NULL;
    if (owned) {
        owned->refs++;
        sample->owned = texture;
        if (owned->source) {
            sample->buffer = wlr_buffer_lock(owned->source);
            sample->external = true;
        }
    } else if (source && wlr_buffer_get_dmabuf(source, &dma)) {
        sample->buffer = wlr_buffer_lock(source);
        sample->external = true;
    } else if (client && client->texture == texture) {
        // In wlroots 0.20 the Vulkan dma-buf importer locks its source buffer
        // for the lifetime of the texture. If this live client texture has
        // lost its source, it is an upload. Clients are free to destroy their
        // wl_buffer immediately after attaching it. Retain the client texture
        // itself until completion, including across an in-place shm update.
        sample->buffer = wlr_buffer_lock(&client->base);
    } else if (node && node->uploaded && node->uploaded->texture == texture) {
        sample->ref = node->uploaded;
        sample->ref->refs++;
    } else {
        sample->key = NULL; // The caller owns the original texture and may release it after this draw.
        copy = copy_texture(frame, texture, encoding, range, timeline, point);
        if (!copy) return false;
        sample->buffer = wlr_buffer_lock(copy);
        wlr_buffer_drop(copy);
        sample->external = true;
    }
    if (!copy && timeline && !vk_wait_fd(frame, wlr_drm_syncobj_timeline_export_sync_file(timeline, point)))
        return false;
    if (sample->external) {
        if (sample->buffer == frame->buffer) return false;
        if (!owned) sample->owned = wlr_texture_from_buffer(frame->device->renderer, sample->buffer);
        if (!sample->owned || !wlr_buffer_get_dmabuf(sample->buffer, &dma)) return false;
        if (!timeline || copy) {
            for (int i = 0; i < dma.n_planes; i++)
                if (!vk_wait_fd(frame, dmabuf_export_fence(dma.fd[i], false))) return false;
        }
    } else if (!owned) {
        frame->flush_uploads = true;
    }
    VkFormat format;
    if (owned) {
        sample->image = owned->image->image;
        format = owned->image->video_copy ? VK_FORMAT_G16_B16R16_2PLANE_420_UNORM : owned->pixels->format;
    } else {
        struct wlr_vk_image_attribs attr;
        wlr_vk_texture_get_image_attribs(sample->owned ? sample->owned : texture, &attr);
        sample->image = attr.image;
        format = attr.format;
    }
    // wlroots 0.20 uploads shm to SHADER_READ_ONLY_OPTIMAL. Imported
    // dma-bufs enter this layout through our queue-family acquire barrier.
    sample->layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    VkSamplerYcbcrConversionInfo conversion = {.sType = VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO};
    if (video_format(format)) {
        if (unit != 0) return false;
        sample->conversion = vk_layout(frame->device, format, encoding, range, nearest);
        if (!sample->conversion) return false;
        conversion.conversion = sample->conversion->conversion;
    }
    if (!vk_ok(
            frame->device,
            vkCreateImageView(frame->device->dev,
                              &(VkImageViewCreateInfo){.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                                                       .pNext = sample->conversion ? &conversion : NULL,
                                                       .image = owned && owned->image->video_copy ?
                                                           owned->image->video_copy->image : sample->image,
                                                       .format = format,
                                                       .viewType = VK_IMAGE_VIEW_TYPE_2D,
                                                       .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}},
                              NULL, &sample->view),
            "view sampled texture"))
        return false;
bind:
    frame->bindings[unit] = (struct vk_binding){sample->view, sample->layout, sample->conversion, nearest};
    return true;
}

bool vk_sample_target(struct vk_frame *frame, unsigned unit, struct vk_image *image, bool nearest) {
    if (!image || !vk_keep_image(frame, image)) return false;
    frame->bindings[unit] = (struct vk_binding){image->view, VK_IMAGE_LAYOUT_GENERAL, NULL, nearest};
    return true;
}
