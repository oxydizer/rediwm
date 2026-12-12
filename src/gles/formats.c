// Query each format/modifier pair. External-only and YUV images are sample
// sources. Only RGB pairs with an ordinary binding can be render targets.
#include "internal.h"

enum layout { UNSUPPORTED, OPAQUE, ALPHA, VIDEO };

static enum layout layout_for(uint32_t format) {
    switch (format) {
    case DRM_FORMAT_XRGB8888:
    case DRM_FORMAT_XBGR8888:
    case DRM_FORMAT_RGBX8888:
    case DRM_FORMAT_BGRX8888:
    case DRM_FORMAT_XRGB2101010:
    case DRM_FORMAT_XBGR2101010:
    case DRM_FORMAT_XBGR16161616F:
    case DRM_FORMAT_RGB565:
    case DRM_FORMAT_BGR565:
    case DRM_FORMAT_RGB888:
    case DRM_FORMAT_BGR888:
        return OPAQUE;
    case DRM_FORMAT_ARGB8888:
    case DRM_FORMAT_ABGR8888:
    case DRM_FORMAT_RGBA8888:
    case DRM_FORMAT_BGRA8888:
    case DRM_FORMAT_ARGB2101010:
    case DRM_FORMAT_ABGR2101010:
    case DRM_FORMAT_ABGR16161616F:
        return ALPHA;
    case DRM_FORMAT_NV12:
    case DRM_FORMAT_NV21:
    case DRM_FORMAT_P010:
    case DRM_FORMAT_P012:
    case DRM_FORMAT_P016:
    case DRM_FORMAT_YUV420:
    case DRM_FORMAT_YVU420:
    case DRM_FORMAT_YUYV:
    case DRM_FORMAT_UYVY:
        return VIDEO;
    default:
        return UNSUPPORTED;
    }
}

bool owned_gles_has_alpha(uint32_t format) {
    return layout_for(format) == ALPHA;
}

static bool add_pair(struct owned_gles *renderer, uint32_t format, uint64_t modifier, bool external) {
    if (external && !gles_extension(&renderer->base, "GL_OES_EGL_image_external")) return true;
    if (!wlr_drm_format_set_add(&renderer->sample, format, modifier)) return false;
    if (external) return wlr_drm_format_set_add(&renderer->external, format, modifier);
    // Limit output/capture negotiation to the RGB targets for which the
    // pass supports blending and readback.
    switch (format) {
    case DRM_FORMAT_ARGB8888:
    case DRM_FORMAT_XRGB8888:
    case DRM_FORMAT_ABGR8888:
    case DRM_FORMAT_XBGR8888:
    case DRM_FORMAT_ARGB2101010:
    case DRM_FORMAT_XRGB2101010:
    case DRM_FORMAT_ABGR2101010:
    case DRM_FORMAT_XBGR2101010:
        if (!gbm_device_is_format_supported(renderer->device->gbm, format, GBM_BO_USE_RENDERING)) return true;
        return wlr_drm_format_set_add(&renderer->device->render, format, modifier);
    default:
        return true;
    }
}

static bool add_format(struct owned_gles *renderer, PFNEGLQUERYDMABUFMODIFIERSEXTPROC query,
        uint32_t format) {
    enum layout layout = layout_for(format);
    if (layout == UNSUPPORTED) return true;
    EGLint count;
    if (!query(renderer->egl.display, format, 0, NULL, NULL, &count)) return true;
    if (count <= 0) return add_pair(renderer, format, DRM_FORMAT_MOD_INVALID, layout == VIDEO);
    EGLuint64KHR *modifiers = calloc(count, sizeof(*modifiers));
    EGLBoolean *external = calloc(count, sizeof(*external));
    bool ok = modifiers && external && query(renderer->egl.display, format, count, modifiers, external, &count);
    bool all_external = true;
    for (int i = 0; ok && i < count; i++) {
        bool sampler_only = external[i] || layout == VIDEO;
        all_external &= sampler_only;
        ok = add_pair(renderer, format, modifiers[i], sampler_only);
    }
    free(modifiers);
    free(external);
    return ok && add_pair(renderer, format, DRM_FORMAT_MOD_INVALID, all_external);
}

bool owned_gles_init_formats(struct owned_gles *renderer) {
    PFNEGLQUERYDMABUFFORMATSEXTPROC query =
        (PFNEGLQUERYDMABUFFORMATSEXTPROC)eglGetProcAddress("eglQueryDmaBufFormatsEXT");
    PFNEGLQUERYDMABUFMODIFIERSEXTPROC modifiers =
        (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
    EGLint count;
    if (!query || !modifiers || !owned_gles_init_shm(renderer) ||
            !query(renderer->egl.display, 0, NULL, &count) || count <= 0) return false;
    EGLint *formats = calloc(count, sizeof(*formats));
    bool ok = formats && query(renderer->egl.display, count, formats, &count);
    for (int i = 0; ok && i < count; i++) ok = add_format(renderer, modifiers, formats[i]);
    free(formats);
    return ok && wlr_drm_format_set_get(&renderer->device->render, DRM_FORMAT_XRGB8888) &&
        wlr_drm_format_set_get(&renderer->device->render, DRM_FORMAT_ARGB8888);
}
