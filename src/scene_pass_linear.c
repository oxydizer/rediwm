// Linear composition and output encoding.
// Part of scene_pass.c. A linear pass blends in linear light (BT.2020, 1.0 =
// SDR white) into an FP16 image of the output kept by the caller, then encodes
// the parts the output's buffer lacks. Nothing here is built or allocated
// until an output asks for it.
#include "scene_pass_internal.h"
#ifndef GL_HALF_FLOAT
#define GL_HALF_FLOAT 0x140B
#endif
#ifndef GL_RGBA16F_EXT
#define GL_RGBA16F_EXT 0x881A
#endif

// The first FP16 texture format a framebuffer accepts here: sized with the ES 3
// type, sized with the OES type, unsized (ES 2 with OES_texture_half_float).
// Glass samples these images bilinearly, which ES 2 allows only with
// OES_texture_half_float_linear.
static bool probe_half(struct rediwm_scene_renderer *r) {
    const char *version = (const char *)glGetString(GL_VERSION);
    const bool es3 = version && strncmp(version, "OpenGL ES ", 10) == 0 && version[10] >= '3';
    if (!es3 && !wlr_gles2_renderer_check_ext(r->renderer, "GL_OES_texture_half_float_linear")) return false;
    const struct { GLint internal; GLenum type; } candidates[] = {
        {GL_RGBA16F_EXT, GL_HALF_FLOAT}, {GL_RGBA16F_EXT, GL_HALF_FLOAT_OES}, {GL_RGBA, GL_HALF_FLOAT_OES},
    };
    GLuint tex, fbo;
    glGenTextures(1, &tex);
    glGenFramebuffers(1, &fbo);
    bool found = false;
    while (glGetError() != GL_NO_ERROR) {}
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]) && !found; i++) {
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexImage2D(GL_TEXTURE_2D, 0, candidates[i].internal, 4, 4, 0, GL_RGBA, candidates[i].type, NULL);
        if (glGetError() != GL_NO_ERROR) continue;
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE && glGetError() == GL_NO_ERROR) {
            r->half_internal = candidates[i].internal;
            r->half_type = candidates[i].type;
            found = true;
        }
    }
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &tex);
    while (glGetError() != GL_NO_ERROR) {}
    return found;
}

bool scene_pass_linear_build(struct rediwm_scene_renderer *r) {
    bool ok = true;
    if (!r->lin.id) ok = scene_pass_program_init(r, &r->lin, PROGRAM_BIT_LIN, SHADER_SHAPED, SHADER_LINEAR) && ok;
    if (r->shaped_external.id && !r->lin_external.id) ok = scene_pass_program_init(r, &r->lin_external, PROGRAM_BIT_LIN_EXTERNAL, SHADER_SHAPED, SHADER_LINEAR | SHADER_EXTERNAL) && ok;
    if (r->shaped_poly.id && !r->lin_poly.id) ok = scene_pass_program_init(r, &r->lin_poly, PROGRAM_BIT_LIN_POLY, SHADER_SHAPED, SHADER_LINEAR | SHADER_POLY) && ok;
    if (r->shaped_poly_external.id && !r->lin_poly_external.id) ok = scene_pass_program_init(r, &r->lin_poly_external,
        PROGRAM_BIT_LIN_POLY_EXTERNAL, SHADER_SHAPED, SHADER_LINEAR | SHADER_POLY | SHADER_EXTERNAL) && ok;
    if (!r->encode.id) scene_pass_program_init(r, &r->encode, PROGRAM_BIT_ENCODE, SHADER_ENCODE, 0);
    ok = r->encode.id && ok;
    ok = scene_pass_ribbon_build_linear(r) && ok;
    if (!ok) wlr_log(WLR_ERROR, "scene pass: a linear program failed to build; linear passes using it fail");
    return ok;
}

void scene_pass_linear_destroy(struct rediwm_scene_renderer *r) {
    struct program *programs[] = {&r->lin, &r->lin_external, &r->lin_poly, &r->lin_poly_external,
        &r->ribbon_lin, &r->encode};
    for (size_t i = 0; i < sizeof(programs) / sizeof(programs[0]); i++) {
        glDeleteProgram(programs[i]->id);
        *programs[i] = (struct program){0};
    }

}

bool rediwm_scene_renderer_enable_linear(struct rediwm_scene_renderer *r) {
    assert(!r->active);
    if (r->linear_tried) return r->has_linear;
    r->linear_tried = true;
    if (!r->has_shapes) return false;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    // The base programs' twins, the encode and, if ribbons are on, theirs. The
    // flag is set first so a twin built later (enable_external) is not missed.
    r->has_linear = r->vk ? scene_vk.linear(r->vk) : probe_half(r);
    if (!r->has_linear) {
        wlr_log(WLR_ERROR, "scene pass: no renderable FP16 texture format, so no output blends in linear light");
    } else if (!scene_pass_linear_build(r) && (!r->lin.id || !r->encode.id)) {
        // Only the plain twin or the encode is fatal: without them nothing draws.
        scene_pass_linear_destroy(r);
        r->has_linear = false;
    }
    scene_pass_leave(r, &state);
    return r->has_linear;
}

bool rediwm_scene_renderer_ensure_linear_target(struct rediwm_scene_renderer *r,
        struct rediwm_linear_target **target, int width, int height, bool *fresh) {
    assert(!r->active);
    *fresh = false;
    if (!r->has_linear || width <= 0 || height <= 0 || width > 16384 || height > 16384) return false;
    struct rediwm_linear_target *t = *target;
    if (t && t->width == width && t->height == height) return true;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    if (!t) {
        t = calloc(1, sizeof(*t));
        if (!t) { scene_pass_leave(r, &state); return false; }
        *target = t;
    }
    const bool ok = scene_target_size(r, t, true, true, width, height);
    scene_pass_leave(r, &state);
    *fresh = ok;
    return ok;
}

void rediwm_scene_renderer_destroy_linear_target(struct rediwm_scene_renderer *r, struct rediwm_linear_target *t) {
    if (!t) return;
    assert(!r->active);
    struct gl_state state;
    if (scene_pass_enter(r, &state)) {
        scene_target_finish(r, t);
        scene_pass_leave(r, &state);
    }
    free(t);
}

struct wlr_render_pass *rediwm_scene_pass_begin_linear(struct rediwm_scene_renderer *r,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options,
        struct rediwm_linear_target *target) {
    if (!r->has_linear || !target || target->width != buffer->width || target->height != buffer->height)
        return NULL;
    struct wlr_render_pass *base = rediwm_scene_pass_begin(r, buffer, options);
    if (!base) return NULL;
    struct pass *p = owned_pass(base);
    p->linear = target;
    scene_pass_target(p, target, buffer->width, buffer->height);
    return base;
}

static bool encode_usable(const struct rediwm_pass_encode *e) {
    if (!e) return true;
    if (e->pq && !(isfinite(e->sdr_white) && e->sdr_white >= 1 && e->sdr_white <= 10000)) return false;
    for (int i = 0; i < 9; i++) if (!isfinite(e->adjust[i])) return false;
    return true;
}
void rediwm_scene_pass_encode(struct wlr_render_pass *base, const pixman_region32_t *region,
        const struct rediwm_pass_encode *options) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed) return;
    if (!p->linear || p->redirected || p->encoded || !r->encode.id || !encode_usable(options)) {
        p->failed = true;
        return;
    }
    if (!pixman_region32_not_empty((pixman_region32_t *)region)) { p->encoded = true; return; }
    scene_pass_target(p, NULL, p->buffer->width, p->buffer->height);
    scene_pass_bind(p, &r->encode, WLR_RENDER_BLEND_MODE_NONE);
    uniform_2f(&r->encode, r->encode.loc.target, p->buffer->width, p->buffer->height);
    static const float identity[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    bool adjusted = false;
    if (options) for (int i = 0; i < 9; i++) if (options->adjust[i] != 0) adjusted = true;
    uniform_mat3(&r->encode, r->encode.loc.adjust, adjusted ? options->adjust : identity);
    uniform_1f(&r->encode, r->encode.loc.mode, options && options->pq ? 1.f : options && options->tone_map ? 2.f : 0.f);
    uniform_1f(&r->encode, r->encode.loc.white, options && options->pq ? options->sdr_white / 10000.f : 1.f);
    scene_pass_sample_target(p, p->linear, true);

    scene_pass_draw(p, region);
    p->encoded = true;
}
