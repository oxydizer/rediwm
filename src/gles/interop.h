// The scene pass needs GL objects, never the renderer's private layout.
#pragma once
#include <EGL/egl.h>
#include <wlr/render/gles2.h>

struct gles_context {
    EGLDisplay display;
    EGLContext context;
};

bool gles_context_get(struct wlr_renderer *, struct gles_context *);
bool gles_extension(struct wlr_renderer *, const char *name);
GLuint gles_buffer_fbo(struct wlr_renderer *, struct wlr_buffer *);
bool gles_texture_get(struct wlr_renderer *, struct wlr_texture *, struct wlr_gles2_texture_attribs *);
