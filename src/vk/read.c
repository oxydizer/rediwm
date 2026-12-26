// CPU capture is synchronous. Reuse one mapped readback buffer on the
// compositor thread and wait for this copy, never for the whole device.
#include "owned.h"
#include "../platform/dmabuf_sync.h"

uint32_t vk_preferred_format(struct wlr_texture *base) {
    const struct vk_pixels *source = vk_owned_texture(base)->pixels;
    if (!source->bytes) return DRM_FORMAT_INVALID;
    if (source->bytes == 4) return source->fourcc;
    return source->alpha ? DRM_FORMAT_ABGR8888 : DRM_FORMAT_XBGR8888;
}

static bool copy_image(struct owned_vk_texture *texture, struct vk_frame *frame, const struct wlr_box *box) {
    struct vk_device *device = frame->device;
    const VkCommandBuffer commands = frame->commands->draws;
    VkImageLayout layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    VkAccessFlags access = VK_ACCESS_SHADER_READ_BIT;
    uint32_t foreign = VK_QUEUE_FAMILY_IGNORED, queue = VK_QUEUE_FAMILY_IGNORED;
    if (texture->source) {
        struct wlr_dmabuf_attributes dma;
        if (!wlr_buffer_get_dmabuf(texture->source, &dma)) return false;
        for (int i = 0; i < dma.n_planes; i++)
            if (!vk_wait_fd(frame, dmabuf_export_fence(dma.fd[i], false))) return false;
        layout = VK_IMAGE_LAYOUT_GENERAL;
        access = 0;
        foreign = VK_QUEUE_FAMILY_FOREIGN_EXT;
        queue = device->family;
    } else vk_record_upload(frame->commands->acquire, texture);

    const VkImage image = texture->image->image;
    vk_barrier(commands, image, foreign, queue, layout, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        access, VK_ACCESS_TRANSFER_READ_BIT);
    const VkBufferImageCopy copy = {.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
        .imageOffset = {box->x, box->y, 0}, .imageExtent = {box->width, box->height, 1}};
    vkCmdCopyImageToBuffer(commands, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        device->owned->readback.buffer, 1, &copy);
    vk_barrier(commands, image, queue, foreign, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, layout,
        VK_ACCESS_TRANSFER_READ_BIT, access);
    if (!vk_transfer_finish(frame)) return false;
    vk_upload_submitted(texture, NULL);
    return true;
}

static unsigned depth(VkFormat format) {
    return format == VK_FORMAT_A2R10G10B10_UNORM_PACK32 ||
        format == VK_FORMAT_A2B10G10R10_UNORM_PACK32 ? 10 : 8;
}

static bool blue_first(VkFormat format) {
    return format == VK_FORMAT_B8G8R8A8_UNORM || format == VK_FORMAT_A2R10G10B10_UNORM_PACK32;
}

static uint32_t scale(uint32_t value, uint32_t from, uint32_t to) {
    return (value * to + from / 2) / from;
}

static uint32_t unorm(float value, uint32_t maximum) {
    if (!(value > 0.f)) return 0;
    return value >= 1.f ? maximum : (uint32_t)(value * maximum + 0.5f);
}

static uint32_t convert(const uint8_t *data, const struct vk_pixels *source, unsigned bits, bool swap, bool opaque) {
    const uint32_t mask = (1u << bits) - 1, alpha_max = UINT32_MAX >> (3 * bits);
    uint32_t low, green, high, alpha;
    if (source->bytes == 4) {
        uint32_t packed;
        memcpy(&packed, data, sizeof(packed));
        const unsigned shift = depth(source->format);
        const uint32_t channel = (1u << shift) - 1;
        low = scale(packed & channel, channel, mask);
        green = scale((packed >> shift) & channel, channel, mask);
        high = scale((packed >> (shift * 2)) & channel, channel, mask);
        alpha = scale(packed >> (shift * 3), UINT32_MAX >> (shift * 3), alpha_max);
    } else if (source->bytes == 2) {
        uint16_t rgb;
        memcpy(&rgb, data, sizeof(rgb));
        low = scale(rgb >> 11, 31, mask);
        green = scale((rgb >> 5) & 63, 63, mask);
        high = scale(rgb & 31, 31, mask);
        alpha = alpha_max;
    } else {
        _Float16 rgba[4];
        memcpy(rgba, data, sizeof(rgba));
        low = unorm(rgba[0], mask);
        green = unorm(rgba[1], mask);
        high = unorm(rgba[2], mask);
        alpha = unorm(rgba[3], alpha_max);
    }
    return (swap ? high : low) | (green << bits) | ((swap ? low : high) << (bits * 2)) |
        ((opaque ? alpha_max : alpha) << (bits * 3));
}

static void copy_rows(const uint8_t *data, const struct vk_pixels *source, const struct vk_pixels *dest,
        const struct wlr_box *box, const struct wlr_texture_read_pixels_options *options) {
    const bool opaque = !source->alpha && dest->alpha;
    const bool swap = blue_first(source->format) != blue_first(dest->format);
    const unsigned bits = depth(dest->format);
    uint8_t *start = (uint8_t *)options->data + (size_t)options->dst_y * options->stride + (size_t)options->dst_x * dest->bytes;
    for (int y = 0; y < box->height; y++) {
        uint8_t *row = start + (size_t)y * options->stride;
        if (source->format == dest->format && !opaque) {
            memcpy(row, data, (size_t)box->width * dest->bytes);
        } else if (source->bytes == 4 && bits == depth(source->format)) {
            const uint32_t mask = (1u << bits) - 1;
            const unsigned shift = 2 * bits;
            for (int x = 0; x < box->width; x++) {
                uint32_t pixel;
                memcpy(&pixel, data + 4 * x, sizeof(pixel));
                if (swap) {
                    uint32_t diff = (pixel ^ (pixel >> shift)) & mask;
                    pixel ^= diff | (diff << shift);
                }
                if (opaque) pixel |= UINT32_MAX << (3 * bits);
                memcpy(row + 4 * x, &pixel, sizeof(pixel));
            }
        } else {
            for (int x = 0; x < box->width; x++) {
                uint32_t pixel = convert(data + x * source->bytes, source, bits, swap, opaque);
                memcpy(row + 4 * x, &pixel, sizeof(pixel));
            }
        }
        data += (size_t)box->width * source->bytes;
    }
}

bool vk_texture_read(struct wlr_texture *base, const struct wlr_texture_read_pixels_options *options) {
    struct owned_vk *owner = vk_owner(base->renderer);
    struct owned_vk_texture *texture = vk_owned_texture(base);
    const struct vk_pixels *dest = vk_pixels(options->format);
    if (!options->data || !texture->pixels->bytes || !dest) return false;
    // Linear backdrop readback must preserve half floats, including values
    // outside SDR. Only identical FP16 layouts can use the raw row copy.
    if (dest->bytes != 4 && !(dest->fourcc == DRM_FORMAT_ABGR16161616F && dest == texture->pixels))
        return false;
    struct wlr_box box;
    wlr_texture_read_pixels_options_get_src_box(options, base, &box);
    if (box.x < 0 || box.y < 0 || box.width <= 0 || box.height <= 0 ||
            (uint64_t)box.x + box.width > base->width || (uint64_t)box.y + box.height > base->height ||
            ((uint64_t)options->dst_x + box.width) * dest->bytes > options->stride ||
            (uint64_t)options->dst_y + box.height > SIZE_MAX / options->stride) return false;
    if ((uint64_t)box.width * box.height > SIZE_MAX / texture->pixels->bytes) return false;
    size_t size = (size_t)box.width * box.height * texture->pixels->bytes;
    if (!vk_stage_create(&owner->gpu, &owner->readback, size, true)) return false;
    struct vk_frame *frame = vk_transfer_begin(&owner->gpu);
    if (!frame) return false;
    bool ok = copy_image(texture, frame, &box);
    vk_frame_destroy(frame);
    if (ok) copy_rows(owner->readback.mapped, texture->pixels, dest, &box, options);
    return ok;
}
