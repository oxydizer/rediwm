// EGL plane layout shared by the production YUV and native RGB import paths.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <drm_fourcc.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>

enum { SCENE_DMA_PLANES = 4 };
static inline EGLImageKHR scene_dma_image(PFNEGLCREATEIMAGEKHRPROC create_image, EGLDisplay display,
        int width, int height, uint32_t format, uint64_t modifier, int n_planes, const int *fd,
        const uint32_t *offset, const uint32_t *stride, EGLint encoding, EGLint range) {
    static const EGLint plane_fd[] = {EGL_DMA_BUF_PLANE0_FD_EXT, EGL_DMA_BUF_PLANE1_FD_EXT,
        EGL_DMA_BUF_PLANE2_FD_EXT, EGL_DMA_BUF_PLANE3_FD_EXT};
    static const EGLint mod_lo[] = {EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE1_MODIFIER_LO_EXT,
        EGL_DMA_BUF_PLANE2_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE3_MODIFIER_LO_EXT};
    EGLint attrs[11 + SCENE_DMA_PLANES * 10] = {
        EGL_WIDTH, width, EGL_HEIGHT, height, EGL_LINUX_DRM_FOURCC_EXT, format};
    size_t n = 6;
    if (encoding != EGL_NONE) {
        attrs[n++] = EGL_YUV_COLOR_SPACE_HINT_EXT;
        attrs[n++] = encoding;
        attrs[n++] = EGL_SAMPLE_RANGE_HINT_EXT;
        attrs[n++] = range;
    }
    // EGL specifies offset and pitch immediately after each plane's fd token.
    if (n_planes < 1 || n_planes > SCENE_DMA_PLANES) return EGL_NO_IMAGE_KHR;
    const bool modifiers = modifier != DRM_FORMAT_MOD_INVALID &&
        strstr(eglQueryString(display, EGL_EXTENSIONS), "EGL_EXT_image_dma_buf_import_modifiers") != NULL;
    if (!modifiers && (n_planes == 4 ||
            (modifier != DRM_FORMAT_MOD_INVALID && modifier != DRM_FORMAT_MOD_LINEAR))) return EGL_NO_IMAGE_KHR;
    for (int i = 0; i < n_planes; i++) {
        attrs[n++] = plane_fd[i]; attrs[n++] = fd[i];
        attrs[n++] = plane_fd[i] + 1; attrs[n++] = offset[i];
        attrs[n++] = plane_fd[i] + 2; attrs[n++] = stride[i];
        if (modifiers) {
            attrs[n++] = mod_lo[i]; attrs[n++] = (uint32_t)modifier;
            attrs[n++] = mod_lo[i] + 1; attrs[n++] = (uint32_t)(modifier >> 32);
        }
    }
    attrs[n] = EGL_NONE;
    return create_image(display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
}
