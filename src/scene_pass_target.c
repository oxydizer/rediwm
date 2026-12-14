// Scratch images and viewport changes shared by glass, panes, cards and HDR.
#include "scene_pass_internal.h"
#include <drm_fourcc.h>
#include <wlr/render/allocator.h>
#include <wlr/render/drm_format_set.h>

// wlroots 0.20 exposes this renderer callback but no public getter.
// Window capture and offscreen passes both need renderable modifiers.
const struct wlr_drm_format *rediwm_scene_render_format(struct wlr_renderer *renderer, uint32_t format) {
    const struct wlr_renderer_impl *impl = renderer->private.impl;
    const struct wlr_drm_format_set *set = impl->get_render_formats ? impl->get_render_formats(renderer) : NULL;
    return set ? wlr_drm_format_set_get(set, format) : NULL;
}

struct wlr_buffer *rediwm_scene_allocate_buffer(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator,
        uint32_t fourcc, int width, int height) {
    if (r->vk) return scene_vk.allocate(r->vk, fourcc, width, height);
    // Match output negotiation. Forcing implicit tiling can produce a
    // buffer GBM exports successfully but EGL cannot bind (NVIDIA).
    const struct wlr_drm_format *format = rediwm_scene_render_format(r->renderer, fourcc);
    return format ? wlr_allocator_create_buffer(allocator, width, height, format) : NULL;
}

bool scene_target_size(struct rediwm_scene_renderer *r, struct rediwm_linear_target *target,
        bool linear, bool nearest, int width, int height) {
    if (width <= 0 || height <= 0) return false;
    if (target->width == width && target->height == height && target->linear == linear) return true;
    if (r->vk) return scene_vk.size(r->vk, target, linear, width, height);
    if (width > r->target_limit[0] || height > r->target_limit[1]) {
        wlr_log(WLR_ERROR, "scene pass: GLES attachment %dx%d exceeds texture or viewport limits", width, height);
        return false;
    }
    if (!target->tex) glGenTextures(1, &target->tex);
    if (!target->fbo) glGenFramebuffers(1, &target->fbo);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, target->tex);
    glTexImage2D(GL_TEXTURE_2D, 0, linear ? r->half_internal : GL_RGBA, width, height,
        0, GL_RGBA, linear ? r->half_type : GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, nearest ? GL_NEAREST : GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, nearest ? GL_NEAREST : GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindFramebuffer(GL_FRAMEBUFFER, target->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, target->tex, 0);
    const bool ok = glGetError() == GL_NO_ERROR && glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
#ifdef REDIWM_FRAME_TRACE
    wlr_log(WLR_INFO, "scene storage tex=%u bytes=%zu ok=%d", target->tex,
        ok ? (size_t)width * height * (linear ? 8 : 4) : 0, ok);
#endif
    target->width = ok ? width : 0;
    target->height = ok ? height : 0;
    target->linear = linear;
    return ok;
}

void scene_target_finish(struct rediwm_scene_renderer *r, struct rediwm_linear_target *target) {
    if (r->vk) { scene_vk.release(target->vk); *target = (struct rediwm_linear_target){0}; return; }
#ifdef REDIWM_FRAME_TRACE
    if (target->tex) wlr_log(WLR_INFO, "scene storage tex=%u bytes=0 release", target->tex);
#endif
    glDeleteTextures(1, &target->tex);
    glDeleteFramebuffers(1, &target->fbo);
    *target = (struct rediwm_linear_target){0};
}

void scene_pass_target(struct pass *p, struct rediwm_linear_target *target, int width, int height) {
    if (p->vk) { if (!scene_vk.target(p->vk, target ? target->vk : NULL, width, height)) p->failed = true; return; }
    glBindFramebuffer(GL_FRAMEBUFFER, target ? target->fbo :
        gles_buffer_fbo(p->renderer->renderer, p->buffer));
    glViewport(0, 0, width, height);
}

void scene_pass_clear(struct pass *p, float alpha) {
    if (p->vk) { if (!scene_vk.clear(p->vk, alpha)) p->failed = true; return; }
    glDisable(GL_SCISSOR_TEST);
    glClearColor(0, 0, 0, alpha);
    glClear(GL_COLOR_BUFFER_BIT);
}

void scene_pass_sample_target(struct pass *p, const struct rediwm_linear_target *target, bool nearest) {
    if (p->vk) { if (!scene_vk.sample(p->vk, 0, target->vk, nearest)) p->failed = true; return; }
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, target->tex);
}
