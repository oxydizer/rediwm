// Stage 3 drawing backend. No output, scene traversal or geometry policy here.
#include "scene_pass_internal.h"
#include "scene_dmabuf.h"
#include <drm_fourcc.h>
#include <gles_sources.h>

// The parts: this file holds the renderer, its GL state and programs;
// scene_pass_draw.c the pass and its draws (rects, textures, shapes, shadows,
// dim); scene_pass_backdrop.c the glass backdrops. Shared types and helpers
// are in scene_pass_internal.h.

// The saved context is the renderer's own, bound without surfaces: entering and
// leaving need no eglMakeCurrent.
static bool scene_pass_is_own(const struct gl_state *s, EGLContext own) {
    return s->context == own && s->previous_display == s->display &&
        s->draw == EGL_NO_SURFACE && s->read == EGL_NO_SURFACE;
}
bool scene_pass_enter(struct rediwm_scene_renderer *r, struct gl_state *s) {
    if (r->vk) return true;
    s->display = r->egl.display;
    s->previous_display = eglGetCurrentDisplay();
    s->context = eglGetCurrentContext();
    s->draw = eglGetCurrentSurface(EGL_DRAW);
    s->read = eglGetCurrentSurface(EGL_READ);
    // With nothing current, leave the renderer's context bound afterwards. Every
    // wlroots upload and pass saves the current context and restores it; restoring
    // "none" unbinds, which makes Mesa flush and rebind on the next call (6% of a
    // frame's instructions, kernel time on top). Bound, the restores are no-ops.
    const EGLContext own = r->egl.context;
    if (s->context == EGL_NO_CONTEXT) {
        s->previous_display = s->display;
        s->context = own;
        s->draw = s->read = EGL_NO_SURFACE;
        if (!eglMakeCurrent(s->display, EGL_NO_SURFACE, EGL_NO_SURFACE, own)) return false;
    } else if (!scene_pass_is_own(s, own) &&
            !eglMakeCurrent(s->display, EGL_NO_SURFACE, EGL_NO_SURFACE, own)) {
        return false;
    }
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &s->fbo);
    glGetIntegerv(GL_CURRENT_PROGRAM, &s->program);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &s->array_buffer);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &s->active_texture);
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &s->texture);
    if (r->has_external) glGetIntegerv(GL_TEXTURE_BINDING_EXTERNAL_OES, &s->external);
    glGetIntegerv(GL_VIEWPORT, s->viewport);
    glGetIntegerv(GL_SCISSOR_BOX, s->scissor_box);
    glGetIntegerv(GL_BLEND_SRC_RGB, &s->src_rgb);
    glGetIntegerv(GL_BLEND_DST_RGB, &s->dst_rgb);
    glGetIntegerv(GL_BLEND_SRC_ALPHA, &s->src_alpha);
    glGetIntegerv(GL_BLEND_DST_ALPHA, &s->dst_alpha);
    glGetIntegerv(GL_BLEND_EQUATION_RGB, &s->equation_rgb);
    glGetIntegerv(GL_BLEND_EQUATION_ALPHA, &s->equation_alpha);
    s->blend = glIsEnabled(GL_BLEND);
    s->scissor = glIsEnabled(GL_SCISSOR_TEST);
    if (r->has_vao) {
        glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &s->vertex_array);
    } else {
        struct attrib_state *a = &s->attrib;
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &a->enabled);
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_SIZE, &a->size);
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_TYPE, &a->type);
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &a->normalized);
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &a->stride);
        glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &a->buffer);
        glGetVertexAttribPointerv(0, GL_VERTEX_ATTRIB_ARRAY_POINTER, &a->pointer);
    }
    return true;
}
void scene_pass_leave(struct rediwm_scene_renderer *r, struct gl_state *s) {
    if (r->vk) return;
    if (r->has_vao) {
        r->bind_vertex_array(s->vertex_array);
    } else {
        const struct attrib_state *a = &s->attrib;
        glBindBuffer(GL_ARRAY_BUFFER, a->buffer);
        glVertexAttribPointer(0, a->size, a->type, a->normalized, a->stride, a->pointer);
        (a->enabled ? glEnableVertexAttribArray : glDisableVertexAttribArray)(0);
    }
    glBindBuffer(GL_ARRAY_BUFFER, s->array_buffer);
    glBindFramebuffer(GL_FRAMEBUFFER, s->fbo);
    glUseProgram(s->program);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, s->texture);
    if (r->has_external) glBindTexture(GL_TEXTURE_EXTERNAL_OES, s->external);
    glActiveTexture(s->active_texture);
    glViewport(s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    glScissor(s->scissor_box[0], s->scissor_box[1], s->scissor_box[2], s->scissor_box[3]);
    glBlendFuncSeparate(s->src_rgb, s->dst_rgb, s->src_alpha, s->dst_alpha);
    glBlendEquationSeparate(s->equation_rgb, s->equation_alpha);
    (s->blend ? glEnable : glDisable)(GL_BLEND);
    (s->scissor ? glEnable : glDisable)(GL_SCISSOR_TEST);
    if (scene_pass_is_own(s, r->egl.context)) return;
    if (s->previous_display != EGL_NO_DISPLAY)
        eglMakeCurrent(s->previous_display, s->draw, s->read, s->context);
    else
        eglMakeCurrent(s->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
}

static GLuint shader(GLenum type, const char *prefix, const char *source) {
    GLuint id = glCreateShader(type);
    if (!id) return 0;
    const char *strings[] = {prefix, source};
    glShaderSource(id, 2, strings, NULL);
    glCompileShader(id);
    GLint ok;
    glGetShaderiv(id, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(id, sizeof(log), NULL, log);
        wlr_log(WLR_ERROR, "scene pass shader: %s", log);
        glDeleteShader(id);
        return 0;
    }
    return id;
}
bool scene_pass_program_init(struct rediwm_scene_renderer *r, struct program *p, unsigned bit, enum shader_family family, unsigned flags) {
    *p = (struct program){0};
    p->bit = bit;
    p->family = family;
    p->flags = flags;
    p->packed = r->vk != NULL;
    if (p->packed) {
        p->id = 1 + 16 * family + flags;
        get_locations(p, family, flags);
        return true;
    }
    const struct shader_sources *source = &shader_sources[family];
    const char *prefix = source->prefix[flags];
    GLuint vs = shader(GL_VERTEX_SHADER, prefix, source->vert);
    GLuint fs = shader(GL_FRAGMENT_SHADER, prefix, source->frag);
    if (vs && fs) {
        p->id = glCreateProgram();
        glAttachShader(p->id, vs);
        glAttachShader(p->id, fs);
        glBindAttribLocation(p->id, 0, "position");
        glLinkProgram(p->id);
        GLint ok;
        glGetProgramiv(p->id, GL_LINK_STATUS, &ok);
        // The linked executable owns everything needed for draws. Deleting an
        // attached shader only marks it for deletion; detach it as well so the
        // driver can release its source and compiler IR now.
        glDetachShader(p->id, vs);
        glDetachShader(p->id, fs);
        if (!ok) {
            glDeleteProgram(p->id);
            p->id = 0;
        }
    }
    glDeleteShader(vs);
    glDeleteShader(fs);
    if (!p->id) return false;
    get_locations(p, family, flags);
    if (flags & SHADER_EXTERNAL) {
        p->yuv_coefficients = glGetUniformLocation(p->id, "yuv_coefficients");
        p->chroma_sampler = glGetUniformLocation(p->id, "chroma_sampler");
    }
    // Samplers default to unit 0, and two of different types there (the external
    // program's `tex` and `front`) make every draw invalid: `front` is unit 1.
    if (p->loc.front.location >= 0) {
        glUseProgram(p->id);
        glUniform1i(p->loc.front.location, 1);
    }
    return true;
}
#ifndef REDIWM_HAS_VULKAN
const struct scene_vk_backend scene_vk = {0};
struct wlr_renderer *rediwm_owned_vulkan_create(struct wlr_backend *backend) {
    (void)backend;
    return NULL;
}
struct wlr_allocator *rediwm_owned_vulkan_allocator(struct wlr_renderer *renderer) {
    (void)renderer;
    return NULL;
}
bool rediwm_renderer_is_owned_vulkan(struct wlr_renderer *renderer) {
    (void)renderer;
    return false;
}
#endif
bool rediwm_vulkan_automatic_candidate(void) {
    return scene_vk.automatic_candidate && scene_vk.automatic_candidate();
}
struct scene_driver_policy rediwm_driver_policy(struct wlr_renderer *renderer) {
    return rediwm_renderer_is_vulkan(renderer) ? scene_vk.policy(renderer) : (struct scene_driver_policy){0};
}
bool rediwm_vulkan_available(int drm_fd, struct wlr_allocator *allocator) {
    return scene_vk.probe && scene_vk.probe(drm_fd, allocator);
}
bool rediwm_vulkan_built(void) { return scene_vk.matches != NULL; }
struct rediwm_upload_observer rediwm_scene_renderer_upload_observer(struct rediwm_scene_renderer *r) {
    if (!r->vk || rediwm_renderer_is_owned_vulkan(r->renderer)) return (struct rediwm_upload_observer){0};
    return (struct rediwm_upload_observer){r->vk, scene_vk.uploaded};
}
struct wl_signal *rediwm_scene_renderer_busy(struct rediwm_scene_renderer *r) {
    return r->vk ? scene_vk.busy(r->vk) : NULL;
}
bool rediwm_renderer_is_vulkan(struct wlr_renderer *renderer) {
    return scene_vk.matches && scene_vk.matches(renderer);
}

struct rediwm_scene_renderer *rediwm_scene_renderer_create_for_output(struct wlr_renderer *renderer,
        struct wlr_allocator *allocator, struct wl_event_loop *loop) {
    if (!rediwm_renderer_is_vulkan(renderer)) {
        struct rediwm_scene_renderer *gles = rediwm_scene_renderer_create(renderer);
        if (gles && allocator && gles->has_sync && rediwm_renderer_is_owned_gles(renderer)) {
            struct wlr_buffer *probe = rediwm_scene_allocate_buffer(gles, allocator, DRM_FORMAT_ARGB8888, 64, 64);
            gles->exchange_fences = scene_dmabuf_exchange_supported(probe);
            wlr_buffer_drop(probe);
            if (!gles->exchange_fences)
                wlr_log(WLR_INFO, "DMA-BUF sync file exchange unavailable, using driver implicit sync");
        }
        return gles;
    }
    struct rediwm_scene_renderer *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->renderer = renderer;
    r->vk = scene_vk.create(r, allocator, loop);
    if (!r->vk) { free(r); return NULL; }
    r->has_sync = renderer->features.timeline;
    r->has_shapes = r->shapes_tried = scene_pass_program_init(r, &r->shaped, PROGRAM_BIT_SHAPED, SHADER_SHAPED, 0);
    return r;
}
struct rediwm_scene_renderer *rediwm_scene_renderer_create(struct wlr_renderer *renderer) {
    struct gles_context egl;
    if (!gles_context_get(renderer, &egl)) return NULL;
    struct rediwm_scene_renderer *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->renderer = renderer;
    r->egl = egl;
    wl_list_init(&r->yuv_images);
    r->has_external = gles_extension(renderer, "GL_OES_EGL_image_external");
    r->gen_vertex_arrays = (PFNGLGENVERTEXARRAYSOESPROC)eglGetProcAddress("glGenVertexArraysOES");
    r->bind_vertex_array = (PFNGLBINDVERTEXARRAYOESPROC)eglGetProcAddress("glBindVertexArrayOES");
    r->delete_vertex_arrays = (PFNGLDELETEVERTEXARRAYSOESPROC)eglGetProcAddress("glDeleteVertexArraysOES");
    r->has_vao = gles_extension(renderer, "GL_OES_vertex_array_object") &&
        r->gen_vertex_arrays && r->bind_vertex_array && r->delete_vertex_arrays;
    r->create_sync = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
    r->destroy_sync = (PFNEGLDESTROYSYNCKHRPROC)eglGetProcAddress("eglDestroySyncKHR");
    r->wait_sync = (PFNEGLWAITSYNCKHRPROC)eglGetProcAddress("eglWaitSyncKHR");
    r->dup_fence = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)eglGetProcAddress("eglDupNativeFenceFDANDROID");
    r->has_sync = renderer->features.timeline && r->create_sync &&
        r->destroy_sync && r->wait_sync && r->dup_fence;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) { free(r); return NULL; }
    const char *vendor = (const char *)glGetString(GL_VENDOR);
    r->split_linear_yuv = vendor && strstr(vendor, "NVIDIA");
    GLint texture_limit = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &texture_limit);
    glGetIntegerv(GL_MAX_VIEWPORT_DIMS, r->target_limit);
    for (int axis = 0; axis < 2; axis++)
        if (r->target_limit[axis] > texture_limit) r->target_limit[axis] = texture_limit;
    // Every draw goes through the shaped programs; one without a shape costs a
    // uniform branch. A GL program costs the driver 130-150 KiB however small,
    // so the plain ones are gone (stage 5, D4 of docs/plans/scene-graph-stage5.md).
    bool ok = scene_pass_program_init(r, &r->shaped, PROGRAM_BIT_SHAPED, SHADER_SHAPED, 0);
    r->has_shapes = r->shapes_tried = ok;
    if (ok && r->has_vao) {
        r->gen_vertex_arrays(1, &r->vertex_array);
        r->bind_vertex_array(r->vertex_array);
        glGenBuffers(1, &r->vertices);
        glBindBuffer(GL_ARRAY_BUFFER, r->vertices);
        glBufferData(GL_ARRAY_BUFFER, sizeof(positions), positions, GL_STATIC_DRAW);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
        glEnableVertexAttribArray(0);
        ok = r->vertex_array && r->vertices && glGetError() == GL_NO_ERROR;
    }
    if (!ok) {
        if (r->vertex_array) r->delete_vertex_arrays(1, &r->vertex_array);
        glDeleteBuffers(1, &r->vertices);
        glDeleteProgram(r->shaped.id);
        glDeleteProgram(r->shaped_external.id);
    }
    scene_pass_leave(r, &state);
    if (!ok) { free(r); return NULL; }
    gles_set_scene(renderer, r);
    return r;
}
void rediwm_scene_renderer_destroy(struct rediwm_scene_renderer *r) {
    if (!r) return;
    assert(!r->active);
    if (!r->vk) {
        gles_set_scene(r->renderer, NULL);
        scene_pass_yuv_finish(r);
    }
    struct gl_state state;
    if (scene_pass_enter(r, &state)) {
        if (!r->vk) {
            if (r->vertex_array) r->delete_vertex_arrays(1, &r->vertex_array);
            glDeleteBuffers(1, &r->vertices);
            glDeleteProgram(r->shaped.id);
            glDeleteProgram(r->shaped_external.id);
            glDeleteProgram(r->shaped_poly.id);
            glDeleteProgram(r->shaped_poly_external.id);
            glDeleteProgram(r->ribbon.id);
            glDeleteBuffers(1, &r->ribbon_vertices);
            glDeleteProgram(r->blur.id);
            glDeleteProgram(r->blur_paired.id);
            glDeleteProgram(r->area_reduce.id);
            glDeleteProgram(r->pane.id);
            for (size_t i = 0; i < CLIENT_PROGRAMS; i++) glDeleteProgram(r->client[i].id);
            scene_pass_linear_destroy(r);
        }
        for (size_t i = 0; i < 2; i++) {
            struct rediwm_linear_target *t = r->pane_targets[i];
            if (!t) continue;
            scene_target_finish(r, t);
            free(t);
        }
        if (r->card_target) {
            scene_target_finish(r, r->card_target);
            free(r->card_target);
        }
        for (unsigned i = 0; i < 2; i++) {
            scene_target_finish(r, &r->scratch[i].capture);
            scene_target_finish(r, &r->scratch[i].prefix);
            scene_target_finish(r, &r->scratch[i].temp);
        }
        scene_pass_leave(r, &state);
    }
    if (r->vk) scene_vk.destroy(r->vk);
    free(r);
}

// The shaped programs are built with the renderer (stage 5, D4): every draw uses
// them. Kept so callers need not know.
bool rediwm_scene_renderer_enable_shapes(struct rediwm_scene_renderer *r) {
    assert(!r->active);
    return r->has_shapes;
}

bool rediwm_scene_renderer_enable_external(struct rediwm_scene_renderer *r) {
    assert(!r->active);
    if (r->external_tried) return r->external_ok;
    r->external_tried = true;
    if (!r->has_external) return r->external_ok = true;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    r->external_ok = scene_pass_program_init(r, &r->shaped_external, PROGRAM_BIT_SHAPED_EXTERNAL, SHADER_SHAPED, SHADER_EXTERNAL);
    if (r->external_ok && r->has_linear) scene_pass_linear_build(r);
    scene_pass_leave(r, &state);
    return r->external_ok;
}

// The polygon programs: the shaped ones again with POLY defined (scene_pass.h).
bool rediwm_scene_renderer_enable_polygons(struct rediwm_scene_renderer *r) {
    assert(!r->active);
    if (r->polys_tried) return r->has_polys;
    r->polys_tried = true;
    if (!r->has_shapes) return false;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    r->has_polys = scene_pass_program_init(r, &r->shaped_poly, PROGRAM_BIT_SHAPED_POLY, SHADER_SHAPED, SHADER_POLY) &&
        (!r->has_external || scene_pass_program_init(r, &r->shaped_poly_external, PROGRAM_BIT_SHAPED_POLY_EXTERNAL, SHADER_SHAPED, SHADER_POLY | SHADER_EXTERNAL));
    if (!r->has_polys) {
        wlr_log(WLR_ERROR, "scene pass: polygon programs failed to build, outlines are not drawn");
        glDeleteProgram(r->shaped_poly.id);
        glDeleteProgram(r->shaped_poly_external.id);
        r->shaped_poly.id = r->shaped_poly_external.id = 0;
    }
    if (r->has_polys && r->has_linear) scene_pass_linear_build(r);
    scene_pass_leave(r, &state);
    return r->has_polys;
}

static void enable_paired_blur(struct rediwm_scene_renderer *r) {
    static enum { UNREAD, ORIGINAL, PAIRED } requested = UNREAD;
    static bool logged;
    if (requested == UNREAD) {
        const char *name = getenv("REDIWM_BACKDROP_GAUSSIAN");
        requested = !name || strcmp(name, "paired") == 0 ? PAIRED : ORIGINAL;
    }
    const char *reason = "";
    if (requested == PAIRED) {
        if (!r->vk) {
            GLint range[2], precision;
            glGetShaderPrecisionFormat(GL_FRAGMENT_SHADER, GL_HIGH_FLOAT, range, &precision);
            if (precision < 23) reason = " (paired requires 23-bit fragment precision)";
        }
        if (!*reason && !scene_pass_program_init(r, &r->blur_paired, PROGRAM_BIT_NONE, SHADER_BLUR_PAIRED, 0))
            reason = " (paired shader unavailable)";
    }
    if (!logged) {
        wlr_log(WLR_INFO, "backdrop gaussian: %s%s", r->blur_paired.id ? "paired" : "original", reason);
        logged = true;
    }
}

bool rediwm_scene_renderer_enable_backdrops(struct rediwm_scene_renderer *r) {
    assert(!r->active);
    if (r->backdrops_tried) return r->has_backdrops;
    r->backdrops_tried = true;
    if (!r->has_shapes) return false;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    r->has_backdrops = scene_pass_program_init(r, &r->blur, PROGRAM_BIT_BLUR, SHADER_BLUR, 0);
    if (!r->has_backdrops) {
        wlr_log(WLR_ERROR, "scene pass: blur program failed to build, glass is a plain tint");
        glDeleteProgram(r->blur.id);
        r->blur.id = 0;
    } else enable_paired_blur(r);
    scene_pass_leave(r, &state);
    return r->has_backdrops;
}
