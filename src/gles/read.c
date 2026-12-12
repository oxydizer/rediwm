// Capture is synchronous. Read precisely the requested rectangle, preserving
// client row padding and offsets, including when the source is a 10-bit FBO.
#include <GLES3/gl3.h>
#include "internal.h"

static bool packed_10(uint32_t format) {
    return format == DRM_FORMAT_XRGB2101010 || format == DRM_FORMAT_ARGB2101010 ||
        format == DRM_FORMAT_XBGR2101010 || format == DRM_FORMAT_ABGR2101010;
}

uint32_t owned_gles_preferred_read_format(struct wlr_texture *base) {
    struct owned_texture *texture = wl_container_of(base, texture, base);
    if (texture->gl.target != GL_TEXTURE_2D) return DRM_FORMAT_INVALID;
    struct owned_gles *renderer = owned_gles_from_renderer(base->renderer);
    if (renderer->es3 && packed_10(texture->format))
        return texture->gl.has_alpha ? DRM_FORMAT_ABGR2101010 : DRM_FORMAT_XBGR2101010;
    return texture->gl.has_alpha ? DRM_FORMAT_ABGR8888 : DRM_FORMAT_XBGR8888;
}

static bool read_rows(const struct owned_gles *renderer, const struct wlr_box *box,
        const struct wlr_texture_read_pixels_options *options, bool opaque) {
    bool deep = packed_10(options->format);
    bool swap = options->format == DRM_FORMAT_ARGB8888 || options->format == DRM_FORMAT_XRGB8888 ||
        options->format == DRM_FORMAT_ARGB2101010 || options->format == DRM_FORMAT_XRGB2101010;
    GLenum channels = GL_RGBA;
    if (!deep && swap && gles_has_extension(renderer->extensions, "GL_EXT_read_format_bgra")) {
        channels = GL_BGRA_EXT;
        swap = false;
    }
    GLenum type = deep ? GL_UNSIGNED_INT_2_10_10_10_REV_EXT : GL_UNSIGNED_BYTE;
    uint8_t *data = (uint8_t *)options->data + (size_t)options->dst_y * options->stride +
        (size_t)options->dst_x * sizeof(uint32_t);
    GLint align, length = 0, rows = 0, pixels = 0;
    glGetIntegerv(GL_PACK_ALIGNMENT, &align);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    bool direct = options->stride == (size_t)box->width * sizeof(uint32_t);
    if (renderer->es3) {
        glGetIntegerv(GL_PACK_ROW_LENGTH, &length);
        glGetIntegerv(GL_PACK_SKIP_ROWS, &rows);
        glGetIntegerv(GL_PACK_SKIP_PIXELS, &pixels);
        glPixelStorei(GL_PACK_SKIP_ROWS, 0);
        glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
        direct = options->stride % sizeof(uint32_t) == 0;
        glPixelStorei(GL_PACK_ROW_LENGTH, direct ? options->stride / sizeof(uint32_t) : 0);
    }
    if (direct) {
        glReadPixels(box->x, box->y, box->width, box->height, channels, type, data);
    } else {
        for (int y = 0; y < box->height; y++)
            glReadPixels(box->x, box->y + y, box->width, 1, channels, type, data + (size_t)y * options->stride);
    }
    glPixelStorei(GL_PACK_ALIGNMENT, align);
    if (renderer->es3) {
        glPixelStorei(GL_PACK_ROW_LENGTH, length);
        glPixelStorei(GL_PACK_SKIP_ROWS, rows);
        glPixelStorei(GL_PACK_SKIP_PIXELS, pixels);
    }
    if (glGetError() != GL_NO_ERROR) return false;
    // X formats may have undefined padding in an uploaded texture.
    if (swap || opaque) {
        const unsigned shift = deep ? 20 : 16;
        const uint32_t mask = deep ? 1023 : 255;
        for (int y = 0; y < box->height; y++) {
            uint8_t *row = data + (size_t)y * options->stride;
            for (int x = 0; x < box->width; x++) {
                uint32_t value;
                memcpy(&value, row + 4 * x, sizeof(value));
                if (swap) {
                    uint32_t diff = (value ^ (value >> shift)) & mask;
                    value ^= diff | (diff << shift);
                }
                if (opaque) value |= deep ? 0xc0000000 : 0xff000000;
                memcpy(row + 4 * x, &value, sizeof(value));
            }
        }
    }
    return true;
}

bool owned_gles_read(struct wlr_texture *base, const struct wlr_texture_read_pixels_options *options) {
    struct owned_texture *texture = wl_container_of(base, texture, base);
    struct owned_gles *renderer = owned_gles_from_renderer(base->renderer);
    if (texture->gl.target != GL_TEXTURE_2D || !options->data) return false;
    if (packed_10(options->format)) {
        if (!renderer->es3 || !packed_10(texture->format)) return false;
    } else if (options->format != DRM_FORMAT_ARGB8888 && options->format != DRM_FORMAT_XRGB8888 &&
            options->format != DRM_FORMAT_ABGR8888 && options->format != DRM_FORMAT_XBGR8888) return false;
    struct wlr_box box;
    wlr_texture_read_pixels_options_get_src_box(options, base, &box);
    if (box.x < 0 || box.y < 0 || box.width <= 0 || box.height <= 0 ||
            (uint64_t)box.x + box.width > base->width || (uint64_t)box.y + box.height > base->height ||
            ((uint64_t)options->dst_x + box.width) * sizeof(uint32_t) > options->stride ||
            (uint64_t)options->dst_y + box.height > SIZE_MAX / options->stride) return false;
    struct saved_context saved;
    if (!gles_enter(&renderer->egl, &saved)) return false;
    GLint binding;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &binding);
    GLuint fbo = 0;
    if (texture->buffer) {
        fbo = owned_gles_fbo(renderer, texture->buffer);
        if (fbo) glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    } else {
        glGenFramebuffers(1, &fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture->gl.tex, 0);
    }
    bool opaque = !texture->gl.has_alpha && owned_gles_has_alpha(options->format);
    bool ok = fbo && glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE &&
        read_rows(renderer, &box, options, opaque);
    glBindFramebuffer(GL_FRAMEBUFFER, binding);
    if (!texture->buffer) glDeleteFramebuffers(1, &fbo);
    gles_leave(&renderer->egl, &saved);
    return ok;
}
