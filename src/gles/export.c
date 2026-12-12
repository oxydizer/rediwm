// Direct EGLDevice on NVIDIA avoids per-device allocations retained by the
// GBM driver and EGL's GBM platform. Export ordinary DMA-BUFs to the same
// allocator interface. Use GBM if the requested modifier needs it.
#define _POSIX_C_SOURCE 200809L
#include "internal.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static bool same_node(const char *path, int fd) {
    struct stat node, selected;
    return path && stat(path, &node) == 0 && S_ISCHR(node.st_mode) &&
        fstat(fd, &selected) == 0 && selected.st_rdev == node.st_rdev;
}

EGLDisplay owned_gles_device_display(struct owned_gles *renderer, PFNEGLGETPLATFORMDISPLAYEXTPROC platform) {
    const char *client = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    if (!gles_has_extension(client, "EGL_EXT_platform_device")) return EGL_NO_DISPLAY;
    PFNEGLQUERYDEVICESEXTPROC enumerate = (PFNEGLQUERYDEVICESEXTPROC)eglGetProcAddress("eglQueryDevicesEXT");
    PFNEGLQUERYDEVICESTRINGEXTPROC query = (PFNEGLQUERYDEVICESTRINGEXTPROC)eglGetProcAddress("eglQueryDeviceStringEXT");
    EGLint count;
    if (!enumerate || !query || !enumerate(0, NULL, &count) || count <= 0) return EGL_NO_DISPLAY;
    EGLDeviceEXT *devices = calloc(count, sizeof(*devices));
    if (!devices) return EGL_NO_DISPLAY;
    EGLDisplay display = EGL_NO_DISPLAY;
    if (enumerate(count, devices, &count)) {
        for (int i = 0; i < count; i++) {
            // GLVND may enumerate multiple drivers for the same render node.
            const char *ext = query(devices[i], EGL_EXTENSIONS);
            if (!gles_has_extension(ext, "EGL_NV_device_cuda") ||
                    !gles_has_extension(ext, "EGL_EXT_device_drm_render_node") ||
                    !same_node(query(devices[i], EGL_DRM_RENDER_NODE_FILE_EXT), renderer->device->fd)) continue;
            display = platform(EGL_PLATFORM_DEVICE_EXT, devices[i], NULL);
            if (display != EGL_NO_DISPLAY && eglInitialize(display, NULL, NULL)) break;
            display = EGL_NO_DISPLAY;
        }
    }
    free(devices);
    if (display == EGL_NO_DISPLAY) return display;
    const char *ext = eglQueryString(display, EGL_EXTENSIONS);
    renderer->export_query = (PFNEGLEXPORTDMABUFIMAGEQUERYMESAPROC)eglGetProcAddress("eglExportDMABUFImageQueryMESA");
    renderer->export_image = (PFNEGLEXPORTDMABUFIMAGEMESAPROC)eglGetProcAddress("eglExportDMABUFImageMESA");
    if (!gles_has_extension(ext, "EGL_MESA_image_dma_buf_export") ||
            !gles_has_extension(ext, "EGL_KHR_gl_renderbuffer_image") ||
            !gles_has_extension(ext, "EGL_EXT_image_dma_buf_import_modifiers") ||
            !renderer->export_query || !renderer->export_image) {
        eglTerminate(display);
        return EGL_NO_DISPLAY;
    }
    renderer->device->exporter = &renderer->base;
    renderer->device->export_dmabuf = owned_gles_export;
    return display;
}

// The X formats use the same storage as their alpha counterparts. Only
// ignore the alpha bits when the caller explicitly requests the X layout.
static uint32_t storage_format(uint32_t format) {
    switch (format) {
    case DRM_FORMAT_XRGB8888: return DRM_FORMAT_ARGB8888;
    case DRM_FORMAT_XBGR8888: return DRM_FORMAT_ABGR8888;
    case DRM_FORMAT_XBGR2101010: return DRM_FORMAT_ABGR2101010;
    default: return format;
    }
}

static GLenum renderbuffer_format(uint32_t format) {
    switch (storage_format(format)) {
    case DRM_FORMAT_ARGB8888: return GL_BGRA_EXT;
    case DRM_FORMAT_ABGR8888: return GL_RGBA8_OES;
    case DRM_FORMAT_ABGR2101010: return GL_RGB10_A2_EXT;
    default: return GL_NONE;
    }
}

bool owned_gles_allocatable(struct owned_device *device, uint32_t format) {
    if (device->exporter) return renderbuffer_format(format) != GL_NONE;
    return gbm_device_is_format_supported(device->gbm, format, GBM_BO_USE_RENDERING);
}

static bool export_storage(struct owned_gles *renderer, EGLImageKHR image,
        const uint64_t *offered, unsigned count, struct wlr_dmabuf_attributes *dma) {
    EGLuint64KHR modifiers[WLR_DMABUF_MAX_PLANES];
    int format, planes;
    if (!renderer->export_query(renderer->egl.display, image, &format, &planes, modifiers) ||
            (uint32_t)format != storage_format(dma->format) || planes != 1) return false;
    bool allowed = false;
    for (unsigned i = 0; i < count; i++) allowed |= offered[i] == modifiers[0];
    if (!allowed) return false;
    int fd = -1;
    EGLint stride, offset;
    if (!renderer->export_image(renderer->egl.display, image, &fd, &stride, &offset)) return false;
    if (fd < 0) return false;
    if (stride <= 0 || offset < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        close(fd);
        return false;
    }
    dma->n_planes = 1;
    dma->modifier = modifiers[0];
    dma->fd[0] = fd;
    dma->stride[0] = stride;
    dma->offset[0] = offset;
    return true;
}

bool owned_gles_export(struct wlr_renderer *base, const uint64_t *offered, unsigned count,
        struct wlr_dmabuf_attributes *dma) {
    struct owned_gles *renderer = owned_gles_from_renderer(base);
    GLenum format = renderbuffer_format(dma->format);
    struct saved_context saved;
    if (!format || !gles_enter(&renderer->egl, &saved)) return false;
    GLint previous;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &previous);
    GLuint storage;
    glGenRenderbuffers(1, &storage);
    glBindRenderbuffer(GL_RENDERBUFFER, storage);
    glRenderbufferStorage(GL_RENDERBUFFER, format, dma->width, dma->height);
    bool exported = false;
    if (glGetError() == GL_NO_ERROR) {
        EGLImageKHR image = renderer->create_image(renderer->egl.display, renderer->egl.context,
            EGL_GL_RENDERBUFFER_KHR, (EGLClientBuffer)(uintptr_t)storage, NULL);
        if (image != EGL_NO_IMAGE_KHR) {
            exported = export_storage(renderer, image, offered, count, dma);
            renderer->destroy_image(renderer->egl.display, image);
        }
    }
    // The exported fd retains the allocation across EGL and GL teardown.
    glBindRenderbuffer(GL_RENDERBUFFER, previous);
    glDeleteRenderbuffers(1, &storage);
    gles_leave(&renderer->egl, &saved);
    return exported;
}
