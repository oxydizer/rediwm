#define WLR_USE_UNSTABLE
#include "interop.h"
#include <wlr/render/egl.h>
#include <wlr/render/wlr_texture.h>

bool gles_context_get(struct wlr_renderer *renderer, struct gles_context *context) {
    if (!wlr_renderer_is_gles2(renderer)) return false;
    struct wlr_egl *egl = wlr_gles2_renderer_get_egl(renderer);
    context->display = wlr_egl_get_display(egl);
    context->context = wlr_egl_get_context(egl);
    return true;
}

bool gles_extension(struct wlr_renderer *renderer, const char *name) {
    return wlr_gles2_renderer_check_ext(renderer, name);
}

GLuint gles_buffer_fbo(struct wlr_renderer *renderer, struct wlr_buffer *buffer) {
    return wlr_gles2_renderer_get_buffer_fbo(renderer, buffer);
}

bool gles_texture_get(struct wlr_renderer *renderer, struct wlr_texture *texture,
        struct wlr_gles2_texture_attribs *attribs) {
    if (!texture || texture->renderer != renderer || !wlr_texture_is_gles2(texture)) return false;
    wlr_gles2_texture_get_attribs(texture, attribs);
    return true;
}
