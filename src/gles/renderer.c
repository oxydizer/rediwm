// A wlr_renderer with a private surfaceless EGL context on a DRM render node.
// Both the compositor and wlroots (cursor, screencopy) draw through scene_pass.
#define _POSIX_C_SOURCE 200809L
#include "internal.h"
#include "../scene_pass.h"
#include <fcntl.h>
#include <unistd.h>
#include <wlr/backend.h>
#include <xf86drm.h>

static const struct wlr_renderer_impl renderer_impl;

bool rediwm_renderer_is_owned_gles(struct wlr_renderer *base) {
    return base->private.impl == &renderer_impl;
}

struct owned_gles *owned_gles_from_renderer(struct wlr_renderer *base) {
    if (!rediwm_renderer_is_owned_gles(base)) return NULL;
    struct owned_gles *renderer = wl_container_of(base, renderer, base);
    return renderer;
}

void gles_set_scene(struct wlr_renderer *base, struct rediwm_scene_renderer *scene) {
    struct owned_gles *renderer = owned_gles_from_renderer(base);
    if (renderer) renderer->scene = scene;
}

static struct wlr_render_pass *begin_pass(struct wlr_renderer *base,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    struct rediwm_scene_renderer *scene = owned_gles_from_renderer(base)->scene;
    return scene ? rediwm_scene_pass_begin(scene, buffer, options) : NULL;
}

static const struct wlr_drm_format_set *texture_formats(struct wlr_renderer *base, uint32_t caps) {
    struct owned_gles *renderer = owned_gles_from_renderer(base);
    return caps & WLR_BUFFER_CAP_DATA_PTR ? &renderer->shm : NULL;
}

static const struct wlr_drm_format_set *render_formats(struct wlr_renderer *base) {
    return &owned_gles_from_renderer(base)->render;
}

static int drm_fd(struct wlr_renderer *base) {
    return owned_gles_from_renderer(base)->fd;
}

static void destroy(struct wlr_renderer *base) {
    struct owned_gles *renderer = owned_gles_from_renderer(base);
    struct owned_texture *texture, *next;
    wl_list_for_each_safe(texture, next, &renderer->textures, link)
        wlr_texture_destroy(&texture->base);
    owned_gles_finish_images(renderer);
    wlr_drm_format_set_finish(&renderer->shm);
    wlr_drm_format_set_finish(&renderer->render);
    EGLDisplay display = renderer->egl.display;
    EGLContext context = renderer->egl.context;
    if (context != EGL_NO_CONTEXT) {
        if (eglGetCurrentContext() == context)
            eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroyContext(display, context);
    }
    if (display != EGL_NO_DISPLAY) eglTerminate(display);
    if (renderer->device) gbm_device_destroy(renderer->device);
    if (renderer->fd >= 0) close(renderer->fd);
    free(renderer);
}

static const struct wlr_renderer_impl renderer_impl = {
    .get_texture_formats = texture_formats,
    .get_render_formats = render_formats,
    .get_drm_fd = drm_fd,
    .texture_from_buffer = owned_gles_texture,
    .begin_buffer_pass = begin_pass,
    .destroy = destroy,
};

static int open_node(const char *path) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        wlr_log_errno(WLR_ERROR, "Cannot open render node %s", path);
        return -1;
    }
    if (drmGetNodeTypeFromFd(fd) != DRM_NODE_RENDER) {
        wlr_log(WLR_ERROR, "%s is not a DRM render node", path);
        close(fd);
        return -1;
    }
    return fd;
}

static int render_node(struct wlr_backend *backend) {
    const char *path = getenv("WLR_RENDER_DRM_DEVICE");
    if (path) return open_node(path);
    int backend_fd = wlr_backend_get_drm_fd(backend);
    if (backend_fd >= 0) {
        char *node = drmGetRenderDeviceNameFromFd(backend_fd);
        if (!node) return -1;
        int fd = open_node(node);
        free(node);
        return fd;
    }
    // Headless backends have no DRM device of their own.
    int count = drmGetDevices2(0, NULL, 0);
    if (count <= 0) return -1;
    drmDevicePtr *devices = calloc(count, sizeof(*devices));
    if (!devices) return -1;
    int fd = -1;
    count = drmGetDevices2(0, devices, count);
    for (int i = 0; i < count && fd < 0; i++) {
        if (devices[i]->available_nodes & (1 << DRM_NODE_RENDER))
            fd = open_node(devices[i]->nodes[DRM_NODE_RENDER]);
    }
    if (count > 0) drmFreeDevices(devices, count);
    free(devices);
    return fd;
}

static bool init_egl(struct owned_gles *renderer) {
    renderer->device = gbm_create_device(renderer->fd);
    if (!renderer->device) return false;
    PFNEGLGETPLATFORMDISPLAYEXTPROC platform =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
    if (!platform) return false;
    EGLDisplay display = platform(EGL_PLATFORM_GBM_KHR, renderer->device, NULL);
    if (display == EGL_NO_DISPLAY || !eglInitialize(display, NULL, NULL)) return false;
    renderer->egl.display = display;
    const char *extensions = eglQueryString(display, EGL_EXTENSIONS);
    if (!gles_has_extension(extensions, "EGL_KHR_surfaceless_context") ||
            !gles_has_extension(extensions, "EGL_KHR_no_config_context") ||
            !gles_has_extension(extensions, "EGL_EXT_image_dma_buf_import_modifiers") ||
            !eglBindAPI(EGL_OPENGL_ES_API)) return false;
    EGLint attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    renderer->egl.context = eglCreateContext(display, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attributes);
    if (renderer->egl.context == EGL_NO_CONTEXT) return false;
    renderer->create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    renderer->destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    renderer->bind_storage = (PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC)
        eglGetProcAddress("glEGLImageTargetRenderbufferStorageOES");
    return renderer->create_image && renderer->destroy_image && renderer->bind_storage;
}

static bool init_formats(struct owned_gles *renderer) {
    PFNEGLQUERYDMABUFMODIFIERSEXTPROC query =
        (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
    if (!query || !owned_gles_init_shm(renderer)) return false;
    static const uint32_t formats[] = {DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888,
        DRM_FORMAT_XBGR8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XRGB2101010, DRM_FORMAT_XBGR2101010};
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); i++) {
        EGLint count;
        uint32_t format = formats[i];
        if (!query(renderer->egl.display, format, 0, NULL, NULL, &count) || count <= 0) continue;
        EGLuint64KHR *modifiers = calloc(count, sizeof(*modifiers));
        EGLBoolean *external = calloc(count, sizeof(*external));
        bool ok = modifiers && external && query(renderer->egl.display, format,
            count, modifiers, external, &count);
        for (int j = 0; ok && j < count; j++) {
            if (!external[j]) ok = wlr_drm_format_set_add(&renderer->render, format, modifiers[j]);
        }
        free(modifiers);
        free(external);
        if (!ok || (wlr_drm_format_set_get(&renderer->render, format) &&
                !wlr_drm_format_set_add(&renderer->render, format, DRM_FORMAT_MOD_INVALID))) return false;
    }
    return wlr_drm_format_set_get(&renderer->render, DRM_FORMAT_XRGB8888) &&
        wlr_drm_format_set_get(&renderer->render, DRM_FORMAT_ARGB8888);
}

struct wlr_renderer *rediwm_owned_gles_create(struct wlr_backend *backend) {
    if (!(backend->buffer_caps & WLR_BUFFER_CAP_DMABUF)) {
        wlr_log(WLR_ERROR, "Owned GLES requires a DMA-BUF output backend");
        return NULL;
    }
    struct owned_gles *renderer = calloc(1, sizeof(*renderer));
    if (!renderer) return NULL;
    wlr_renderer_init(&renderer->base, &renderer_impl, WLR_BUFFER_CAP_DMABUF);
    wl_list_init(&renderer->images);
    wl_list_init(&renderer->textures);
    renderer->fd = render_node(backend);
    struct saved_context saved;
    if (renderer->fd < 0 || !init_egl(renderer) || !gles_enter(&renderer->egl, &saved)) {
        wlr_log(WLR_ERROR, "Owned GLES device initialization failed (EGL %#x)", eglGetError());
        goto fail;
    }
    renderer->extensions = (const char *)glGetString(GL_EXTENSIONS);
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &renderer->max_texture_size);
    bool ok = gles_extension(&renderer->base, "GL_OES_EGL_image") &&
        gles_extension(&renderer->base, "GL_EXT_texture_format_BGRA8888") &&
        gles_extension(&renderer->base, "GL_EXT_unpack_subimage") && init_formats(renderer);
    if (ok) wlr_log(WLR_INFO, "RediWM GLES on %s (%s), %zu render formats",
        glGetString(GL_RENDERER), glGetString(GL_VERSION), renderer->render.len);
    gles_leave(&renderer->egl, &saved);
    if (ok) return &renderer->base;
    wlr_log(WLR_ERROR, "Owned GLES requires EGLImage, BGRA, unpack subimages and renderable ARGB/XRGB");
fail:
    destroy(&renderer->base);
    return NULL;
}
