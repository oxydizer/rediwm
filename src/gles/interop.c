#include "internal.h"
#include <wlr/render/egl.h>
#include <wlr/render/wlr_texture.h>

bool gles_context_get(struct wlr_renderer *renderer, struct gles_context *context) {
    struct owned_gles *owned = owned_gles_from_renderer(renderer);
    if (owned) {
        *context = owned->egl;
        return true;
    }
    if (!wlr_renderer_is_gles2(renderer)) return false;
    struct wlr_egl *egl = wlr_gles2_renderer_get_egl(renderer);
    context->display = wlr_egl_get_display(egl);
    context->context = wlr_egl_get_context(egl);
    return true;
}

bool gles_extension(struct wlr_renderer *renderer, const char *name) {
    struct owned_gles *owned = owned_gles_from_renderer(renderer);
    if (owned) return gles_has_extension(owned->extensions, name);
    return wlr_gles2_renderer_check_ext(renderer, name);
}

// wlroots 0.20 exposes this renderer callback but no public getter.
// Keep the interface lookup here, beside the renderer type check.
const struct wlr_drm_format *gles_render_format(struct wlr_renderer *renderer, uint32_t format) {
    const struct wlr_renderer_impl *impl = renderer->private.impl;
    const struct wlr_drm_format_set *set = impl->get_render_formats(renderer);
    return set ? wlr_drm_format_set_get(set, format) : NULL;
}

GLuint gles_buffer_fbo(struct wlr_renderer *renderer, struct wlr_buffer *buffer) {
    struct owned_gles *owned = owned_gles_from_renderer(renderer);
    if (owned) return owned_gles_fbo(owned, buffer);
    return wlr_gles2_renderer_get_buffer_fbo(renderer, buffer);
}

bool gles_texture_get(struct wlr_renderer *renderer, struct wlr_texture *texture,
        struct wlr_gles2_texture_attribs *attribs) {
    if (!texture || texture->renderer != renderer) return false;
    if (rediwm_renderer_is_owned_gles(renderer)) {
        struct owned_texture *owned = wl_container_of(texture, owned, base);
        *attribs = owned->gl;
        return true;
    }
    if (!wlr_texture_is_gles2(texture)) return false;
    wlr_gles2_texture_get_attribs(texture, attribs);
    return true;
}

EGLImageKHR gles_import_image(PFNEGLCREATEIMAGEKHRPROC create_image, EGLDisplay display, const struct wlr_dmabuf_attributes *d,
        enum wlr_color_encoding encoding, enum wlr_color_range range) {
    static const EGLint plane_fd[] = {EGL_DMA_BUF_PLANE0_FD_EXT, EGL_DMA_BUF_PLANE1_FD_EXT,
        EGL_DMA_BUF_PLANE2_FD_EXT, EGL_DMA_BUF_PLANE3_FD_EXT};
    static const EGLint mod_lo[] = {EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE1_MODIFIER_LO_EXT,
        EGL_DMA_BUF_PLANE2_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE3_MODIFIER_LO_EXT};
    // EGL specifies offset and pitch immediately after each plane's fd token.
    EGLint attrs[11 + WLR_DMABUF_MAX_PLANES * 10] = {
        EGL_WIDTH, d->width, EGL_HEIGHT, d->height, EGL_LINUX_DRM_FOURCC_EXT, d->format,
    };
    size_t n = 6;
    if (encoding != WLR_COLOR_ENCODING_NONE && encoding != WLR_COLOR_ENCODING_IDENTITY) {
        attrs[n++] = EGL_YUV_COLOR_SPACE_HINT_EXT;
        attrs[n++] = encoding == WLR_COLOR_ENCODING_BT2020 ? EGL_ITU_REC2020_EXT :
            encoding == WLR_COLOR_ENCODING_BT709 ? EGL_ITU_REC709_EXT : EGL_ITU_REC601_EXT;
        attrs[n++] = EGL_SAMPLE_RANGE_HINT_EXT;
        attrs[n++] = range == WLR_COLOR_RANGE_FULL ? EGL_YUV_FULL_RANGE_EXT : EGL_YUV_NARROW_RANGE_EXT;
    }
    if (d->n_planes < 1 || d->n_planes > WLR_DMABUF_MAX_PLANES) return EGL_NO_IMAGE_KHR;
    const bool modifiers = d->modifier != DRM_FORMAT_MOD_INVALID &&
        gles_has_extension(eglQueryString(display, EGL_EXTENSIONS), "EGL_EXT_image_dma_buf_import_modifiers");
    if (!modifiers && (d->n_planes == 4 ||
            (d->modifier != DRM_FORMAT_MOD_INVALID && d->modifier != DRM_FORMAT_MOD_LINEAR))) return EGL_NO_IMAGE_KHR;
    for (int i = 0; i < d->n_planes; i++) {
        if (d->fd[i] < 0 || !d->stride[i] || d->stride[i] > INT32_MAX || d->offset[i] > INT32_MAX)
            return EGL_NO_IMAGE_KHR;
        attrs[n++] = plane_fd[i]; attrs[n++] = d->fd[i];
        attrs[n++] = plane_fd[i] + 1; attrs[n++] = d->offset[i];
        attrs[n++] = plane_fd[i] + 2; attrs[n++] = d->stride[i];
        if (modifiers) {
            attrs[n++] = mod_lo[i]; attrs[n++] = (uint32_t)d->modifier;
            attrs[n++] = mod_lo[i] + 1; attrs[n++] = (uint32_t)(d->modifier >> 32);
        }
    }
    attrs[n] = EGL_NONE;
    return create_image(display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
}
