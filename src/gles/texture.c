// CPU uploads are complete before returning to wlroots. No client buffer
// lock survives the upload, so subsequent commits can update damage in place.
#include "internal.h"

struct upload_format {
    uint32_t fourcc;
    GLenum channels, type;
    unsigned bytes;
    bool alpha;
};

static const struct upload_format uploads[] = {
    {DRM_FORMAT_ARGB8888, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 4, true},
    {DRM_FORMAT_XRGB8888, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 4, false},
    {DRM_FORMAT_ABGR8888, GL_RGBA, GL_UNSIGNED_BYTE, 4, true},
    {DRM_FORMAT_XBGR8888, GL_RGBA, GL_UNSIGNED_BYTE, 4, false},
    {DRM_FORMAT_ABGR2101010, GL_RGBA, GL_UNSIGNED_INT_2_10_10_10_REV_EXT, 4, true},
    {DRM_FORMAT_XBGR2101010, GL_RGBA, GL_UNSIGNED_INT_2_10_10_10_REV_EXT, 4, false},
    {DRM_FORMAT_RGB565, GL_RGB, GL_UNSIGNED_SHORT_5_6_5, 2, false},
};

bool owned_gles_init_shm(struct owned_gles *renderer) {
    for (size_t i = 0; i < sizeof(uploads) / sizeof(uploads[0]); i++) {
        if (!renderer->es3 && uploads[i].type == GL_UNSIGNED_INT_2_10_10_10_REV_EXT) continue;
        if (!wlr_drm_format_set_add(&renderer->shm, uploads[i].fourcc, DRM_FORMAT_MOD_INVALID))
            return false;
    }
    return true;
}

static void texture_destroy(struct wlr_texture *base) {
    struct owned_texture *texture = wl_container_of(base, texture, base);
    struct owned_gles *renderer = owned_gles_from_renderer(base->renderer);
    wl_list_remove(&texture->link);
    struct saved_context saved;
    if (texture->gl.tex && gles_enter(&renderer->egl, &saved)) {
        glDeleteTextures(1, &texture->gl.tex);
        gles_leave(&renderer->egl, &saved);
    }
    wlr_buffer_unlock(texture->buffer);
    free(texture);
}

static bool upload(struct owned_texture *texture, const struct upload_format *format,
        const void *data, size_t stride, const pixman_region32_t *damage) {
    struct owned_gles *renderer = owned_gles_from_renderer(texture->base.renderer);
    if (format->type == GL_UNSIGNED_INT_2_10_10_10_REV_EXT && !renderer->es3) return false;
    if (!data || stride % format->bytes || stride / format->bytes < texture->base.width ||
            stride / format->bytes > INT32_MAX || stride > SIZE_MAX / texture->base.height) return false;
    struct saved_context saved;
    if (!gles_enter(&renderer->egl, &saved)) return false;
    GLint binding, alignment, row_length, skip_rows, skip_pixels;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &binding);
    glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
    glGetIntegerv(GL_UNPACK_ROW_LENGTH_EXT, &row_length);
    glGetIntegerv(GL_UNPACK_SKIP_ROWS_EXT, &skip_rows);
    glGetIntegerv(GL_UNPACK_SKIP_PIXELS_EXT, &skip_pixels);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, stride / format->bytes);
    glPixelStorei(GL_UNPACK_SKIP_ROWS_EXT, 0);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS_EXT, 0);
    if (!damage) {
        texture->format = format->fourcc;
        texture->gl.target = GL_TEXTURE_2D;
        texture->gl.has_alpha = format->alpha;
        glGenTextures(1, &texture->gl.tex);
        glBindTexture(GL_TEXTURE_2D, texture->gl.tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        GLint internal = format->type == GL_UNSIGNED_INT_2_10_10_10_REV_EXT ? GL_RGB10_A2_EXT : format->channels;
        glTexImage2D(GL_TEXTURE_2D, 0, internal, texture->base.width, texture->base.height,
            0, format->channels, format->type, data);
    } else {
        glBindTexture(GL_TEXTURE_2D, texture->gl.tex);
        int count;
        const pixman_box32_t *boxes = pixman_region32_rectangles(damage, &count);
        for (int i = 0; i < count; i++) {
            const pixman_box32_t box = boxes[i];
            const uint8_t *start = (const uint8_t *)data + box.y1 * stride + (size_t)box.x1 * format->bytes;
            glTexSubImage2D(GL_TEXTURE_2D, 0, box.x1, box.y1, box.x2 - box.x1, box.y2 - box.y1,
                format->channels, format->type, start);
        }
    }
    glBindTexture(GL_TEXTURE_2D, binding);
    glPixelStorei(GL_UNPACK_ALIGNMENT, alignment);
    glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, row_length);
    glPixelStorei(GL_UNPACK_SKIP_ROWS_EXT, skip_rows);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS_EXT, skip_pixels);
    bool ok = glGetError() == GL_NO_ERROR;
    gles_leave(&renderer->egl, &saved);
    return ok;
}

static bool texture_update(struct wlr_texture *base, struct wlr_buffer *buffer,
        const pixman_region32_t *damage) {
    struct owned_texture *texture = wl_container_of(base, texture, base);
    if (texture->buffer || buffer->width != (int)base->width || buffer->height != (int)base->height)
        return false;
    // Reject the whole update before computing any client memory offsets.
    if (damage && pixman_region32_not_empty(damage)) {
        const pixman_box32_t *bounds = pixman_region32_extents(damage);
        if (bounds->x1 < 0 || bounds->y1 < 0 || bounds->x2 > buffer->width || bounds->y2 > buffer->height)
            return false;
    }
    void *data;
    size_t stride;
    uint32_t format;
    if (!wlr_buffer_begin_data_ptr_access(buffer, WLR_BUFFER_DATA_PTR_ACCESS_READ, &data, &format, &stride))
        return false;
    bool ok = false;
    if (!damage || format == texture->format) {
        for (size_t i = 0; i < sizeof(uploads) / sizeof(uploads[0]); i++) {
            if (uploads[i].fourcc == format) {
                ok = upload(texture, &uploads[i], data, stride, damage);
                break;
            }
        }
    }
    wlr_buffer_end_data_ptr_access(buffer);
    return ok;
}

static const struct wlr_texture_impl texture_impl = {
    .update_from_buffer = texture_update,
    .read_pixels = owned_gles_read,
    .preferred_read_format = owned_gles_preferred_read_format,
    .destroy = texture_destroy,
};

struct wlr_buffer *owned_gles_texture_buffer(struct wlr_texture *base) {
    if (base->impl != &texture_impl) return NULL;
    struct owned_texture *texture = wl_container_of(base, texture, base);
    return texture->buffer;
}

struct wlr_texture *owned_gles_texture(struct wlr_renderer *base, struct wlr_buffer *buffer) {
    struct owned_gles *renderer = owned_gles_from_renderer(base);
    if (buffer->width <= 0 || buffer->height <= 0 ||
            buffer->width > renderer->max_texture_size || buffer->height > renderer->max_texture_size)
        return NULL;
    struct owned_texture *texture = calloc(1, sizeof(*texture));
    if (!texture) return NULL;
    wlr_texture_init(&texture->base, base, &texture_impl, buffer->width, buffer->height);
    wl_list_insert(&renderer->textures, &texture->link);
    struct wlr_dmabuf_attributes dma;
    bool ok = wlr_buffer_get_dmabuf(buffer, &dma) ?
        owned_gles_bind_image(renderer, buffer, &dma, texture) : texture_update(&texture->base, buffer, NULL);
    if (!ok) {
        texture_destroy(&texture->base);
        return NULL;
    }
    return &texture->base;
}
