// The scene pass needs GL objects, never the renderer's private layout.
#pragma once
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <string.h>
#include <wlr/render/gles2.h>

struct gles_context {
    EGLDisplay display;
    EGLContext context;
};

bool gles_context_get(struct wlr_renderer *, struct gles_context *);
bool gles_extension(struct wlr_renderer *, const char *name);
const struct wlr_drm_format *gles_render_format(struct wlr_renderer *, uint32_t format);
GLuint gles_buffer_fbo(struct wlr_renderer *, struct wlr_buffer *);
bool gles_texture_get(struct wlr_renderer *, struct wlr_texture *, struct wlr_gles2_texture_attribs *);
EGLImageKHR gles_import_image(PFNEGLCREATEIMAGEKHRPROC, EGLDisplay, const struct wlr_dmabuf_attributes *,
    enum wlr_color_encoding, enum wlr_color_range);

static inline bool gles_is_es3(void) {
    const char *version = (const char *)glGetString(GL_VERSION);
    return version && strncmp(version, "OpenGL ES ", 10) == 0 && version[10] >= '3';
}

struct saved_context {
    EGLDisplay display;
    EGLContext context;
    EGLSurface draw, read;
};
static inline bool gles_enter(const struct gles_context *egl, struct saved_context *saved) {
    saved->display = eglGetCurrentDisplay();
    saved->context = eglGetCurrentContext();
    saved->draw = eglGetCurrentSurface(EGL_DRAW);
    saved->read = eglGetCurrentSurface(EGL_READ);
    if (saved->context == egl->context && saved->display == egl->display &&
            saved->draw == EGL_NO_SURFACE && saved->read == EGL_NO_SURFACE) return true;
    return eglMakeCurrent(egl->display, EGL_NO_SURFACE,
        EGL_NO_SURFACE, egl->context);
}
static inline void gles_leave(const struct gles_context *egl, const struct saved_context *saved) {
    if (saved->context == egl->context && saved->display == egl->display &&
            saved->draw == EGL_NO_SURFACE && saved->read == EGL_NO_SURFACE) return;
    if (saved->context != EGL_NO_CONTEXT)
        eglMakeCurrent(saved->display, saved->draw, saved->read, saved->context);
    else
        eglMakeCurrent(egl->display, EGL_NO_SURFACE,
            EGL_NO_SURFACE, EGL_NO_CONTEXT);
}
static inline bool gles_has_extension(const char *extensions, const char *name) {
    if (!extensions) return false;
    size_t len = strlen(name);
    const char *p = extensions;
    while ((p = strstr(p, name))) {
        if ((p == extensions || p[-1] == ' ') && (p[len] == ' ' || p[len] == '\0'))
            return true;
        p += len;
    }
    return false;
}

struct rediwm_scene_renderer;
struct wlr_renderer *rediwm_owned_gles_create(struct wlr_backend *);
struct wlr_allocator *rediwm_owned_gles_allocator(struct wlr_renderer *);
bool rediwm_renderer_is_owned_gles(struct wlr_renderer *);
void gles_set_scene(struct wlr_renderer *, struct rediwm_scene_renderer *);
