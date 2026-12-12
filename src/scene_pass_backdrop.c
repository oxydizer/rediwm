// ---- Backdrops (stage 5b) -------------------------------------------------------
// Part of scene_pass.c.
#include "scene_pass_internal.h"
#include "node.h"

void rediwm_scene_renderer_destroy_backdrop(struct rediwm_scene_renderer *r, struct rediwm_backdrop *b) {
    if (!b) return;
    assert(!r->active);
    struct gl_state state;
    if (scene_pass_enter(r, &state)) {
        scene_target_finish(r, &b->image);
        scene_pass_leave(r, &state);
    }
    free(b);
}
void rediwm_scene_pass_begin_backdrop(struct wlr_render_pass *base, struct wlr_box region, float factor) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed) return;
    if (!r->has_backdrops || p->redirected || region.width <= 0 || region.height <= 0 ||
            region.width > 16384 || region.height > 16384 || !isfinite(factor) || factor < 1 || factor > 64) {
        p->failed = true;
        return;
    }
    // Whole pixels of the image: it covers a little more than the region.
    const int small_w = (int)ceilf(region.width / factor), small_h = (int)ceilf(region.height / factor);
    const bool linear = p->linear != NULL;
    struct blur_scratch *scratch = &r->scratch[linear];
    const int width = scratch->prefix.width > small_w ? scratch->prefix.width : small_w;
    const int height = scratch->prefix.height > small_h ? scratch->prefix.height : small_h;
    if (!scene_target_size(r, &scratch->prefix, linear, false, width, height) ||
            !scene_target_size(r, &scratch->temp, linear, false, width, height)) {
        p->failed = true;
        return;
    }
    p->factor = factor;
    p->small_w = small_w;
    p->small_h = small_h;
    struct wlr_box buffer = {0, 0, p->buffer->width, p->buffer->height};
    if (!wlr_box_intersection(&p->valid, &region, &buffer)) { p->failed = true; return; }
    p->region = region;
    p->redirected = true;
    p->targets_set = 0;
    scene_pass_target(p, &scratch->prefix, small_w, small_h);
    scene_pass_clear(p, 1);
}
void rediwm_scene_pass_end_backdrop(struct wlr_render_pass *base, struct rediwm_backdrop **out, float sigma) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (!p->redirected) { p->failed = true; return; }
    p->redirected = false;
    p->targets_set = 0;
    p->program = 0;
    p->blend_mode = -1;
    const bool linear = p->linear != NULL;
    struct blur_scratch *scratch = &r->scratch[linear];
    if (p->failed || !isfinite(sigma) || sigma <= 0 || sigma > 1024) {
        p->failed = true;
        scene_pass_target(p, p->linear, p->buffer->width, p->buffer->height);
        return;
    }
    struct rediwm_backdrop *b = *out;
    if (!b) {
        b = calloc(1, sizeof(*b));
        if (!b) { p->failed = true; return; }
        *out = b;
    }
    const int small_w = p->small_w, small_h = p->small_h;
    if (!scene_target_size(r, &b->image, linear, false, small_w, small_h)) { p->failed = true; return; }
    b->x = p->region.x;
    b->y = p->region.y;
    b->extent_w = small_w * p->factor;
    b->extent_h = small_h * p->factor;
    // Separable blur: horizontal into scratch, vertical into the backdrop. Only
    // what lies in the buffer is read: beyond it the edge is replicated.
    struct program *g = &r->blur;
    scene_pass_bind(p, g, WLR_RENDER_BLEND_MODE_NONE);
    const float aw = scratch->prefix.width, ah = scratch->prefix.height;
    const float vx1 = (p->valid.x - p->region.x) / p->factor, vy1 = (p->valid.y - p->region.y) / p->factor;
    const float vx2 = fminf(small_w, (p->valid.x + p->valid.width - p->region.x) / p->factor);
    const float vy2 = fminf(small_h, (p->valid.y + p->valid.height - p->region.y) / p->factor);
    uniform_2f(g, g->loc.src_scale, small_w / aw, small_h / ah);
    uniform_1f(g, g->loc.sigma, sigma / p->factor);
    scene_pass_target(p, &scratch->temp, small_w, small_h);
    scene_pass_sample_target(p, &scratch->prefix, false);
    uniform_2f(g, g->loc.step_uv, 1.f / aw, 0);
    uniform_4f(g, g->loc.limits, (vx1 + .5f) / aw, (vy1 + .5f) / ah, (vx2 - .5f) / aw, (vy2 - .5f) / ah);
    scene_pass_draw(p, NULL);
    scene_pass_target(p, &b->image, small_w, small_h);
    scene_pass_sample_target(p, &scratch->temp, false);
    uniform_2f(g, g->loc.step_uv, 0, 1.f / ah);
    uniform_4f(g, g->loc.limits, .5f / aw, (vy1 + .5f) / ah, (small_w - .5f) / aw, (vy2 - .5f) / ah);
    scene_pass_draw(p, NULL);
    scene_pass_target(p, p->linear, p->buffer->width, p->buffer->height);
}
void rediwm_scene_pass_add_backdrop(struct wlr_render_pass *base, const struct rediwm_pass_shape *shape,
        struct wlr_box box, const struct rediwm_pass_backdrop *o) {
    struct pass *p = owned_pass(base);
    struct program *g = shaped_for(p->renderer, shape, false, p->linear != NULL);
    if (p->failed || (o->clip && !pixman_region32_not_empty(o->clip))) return;
    const struct rediwm_backdrop *b = o->backdrop;
    // A blur holds the encoding of the pass that took it.
    if (!g->id || !shape_usable(shape) || !b || !b->image.width || b->image.linear != (p->linear != NULL) || !isfinite(o->saturation) ||
            !isfinite(o->opacity) || !isfinite(o->front_opacity)) {
        p->failed = true;
        return;
    }
    struct wlr_gles2_texture_attribs front = {0};
    if (o->front) {
        if ((!p->vk && !gles_texture_get(p->renderer->renderer, o->front, &front)) || o->front_box.width <= 0 || o->front_box.height <= 0) {
            p->failed = true;
            return;
        }
    }
    const bool has_front = o->front && (p->vk ? scene_vk.supports_front(o->front) : front.target == GL_TEXTURE_2D);
    scene_pass_setup(p, g, box, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    struct rediwm_pass_shape bare = *shape; // the ring belongs to the surface over it
    bare.border = 0;
    scene_pass_set_shape(p, g, &bare);
    uniform_1f(g, g->loc.mode, 3.f);
    uniform_1f(g, g->loc.alpha, o->opacity);
    uniform_1f(g, g->loc.saturation, o->saturation);
    uniform_4f(g, g->loc.bmap, shape->box.x - b->x, shape->box.y - b->y, 1.f / b->extent_w, 1.f / b->extent_h);
    GLint previous_front = 0;
    if (has_front) {
        const struct rediwm_buffer *source = o->front_source;
        struct wlr_drm_syncobj_timeline *timeline = source ? source->wait_timeline : NULL;
        uint64_t point = source ? source->wait_point : 0;
        bool ready = p->vk ? scene_vk.texture(p->vk, 1, o->front, source, timeline, point, true) :
            scene_pass_wait_texture(p, o->front, timeline, point);
        if (!ready) { p->failed = true; return; }
    }
    if (!p->vk) {
        glActiveTexture(GL_TEXTURE1);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &previous_front);
        glBindTexture(GL_TEXTURE_2D, has_front ? front.tex : 0);
        if (has_front) {
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        }
    }
    uniform_1f(g, g->loc.has_front, has_front ? 1.f : 0.f);
    uniform_1f(g, g->loc.front_alpha, o->front_opacity);
    uniform_4f(g, g->loc.fmap, shape->box.x - o->front_box.x, shape->box.y - o->front_box.y,
        has_front ? 1.f / o->front_box.width : 0, has_front ? 1.f / o->front_box.height : 0);
    scene_pass_sample_target(p, &b->image, false);

    apply_dim(p, g);
    scene_pass_draw(p, o->clip);
    if (!p->vk) {
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, previous_front);
        glActiveTexture(GL_TEXTURE0);
    }
}

void rediwm_scene_renderer_release_pane(struct rediwm_scene_renderer *r) {
    for (size_t i = 0; i < 2; i++) {
        rediwm_scene_renderer_destroy_linear_target(r, r->pane_targets[i]);
        r->pane_targets[i] = NULL;
    }
    if (r->pane_source != r->card_target) r->pane_source = NULL;
}

void rediwm_scene_renderer_release_cards(struct rediwm_scene_renderer *r) {
    if (r->pane_source == r->card_target) r->pane_source = NULL;
    rediwm_scene_renderer_destroy_linear_target(r, r->card_target);
    r->card_target = NULL;
}

static bool pane_program(struct rediwm_scene_renderer *r) {
    if (r->pane.id) return true;
    return scene_pass_program_init(r, &r->pane, PROGRAM_BIT_NONE, SHADER_PANE, 0);
}

// Redirects the pass into `*slot`, `width`×`height` of it from its origin.
// `grow` keeps larger storage (a card's texture serves every card in turn);
// otherwise the storage is exactly that size.
static bool begin_target(struct pass *p, struct rediwm_linear_target **slot,
        int width, int height, bool grow) {
    struct rediwm_scene_renderer *r = p->renderer;
    const bool linear = p->linear != NULL;
    struct rediwm_linear_target *t = *slot;
    if (!t) {
        *slot = t = calloc(1, sizeof(*t));
        if (!t) return false;
    }
    const bool keep = grow && t->linear == linear;
    const int w = keep && t->width > width ? t->width : width;
    const int h = keep && t->height > height ? t->height : height;
    if (!scene_target_size(r, t, linear, false, w, h)) {
        scene_pass_target(p, p->linear, p->buffer->width, p->buffer->height);
        return false;
    }
    scene_pass_target(p, t, width, height);
    scene_pass_clear(p, 0);
    p->redirected = true;
    p->region = (struct wlr_box){0, 0, width, height};
    p->small_w = width;
    p->small_h = height;
    p->factor = 1;
    p->targets_set = 0;
    r->pane_source = t;
    r->pane_used_w = width;
    r->pane_used_h = height;
    return true;
}

bool rediwm_scene_pass_begin_pane(struct wlr_render_pass *base, int width, int height) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed || p->redirected || width <= 0 || height <= 0 || !pane_program(r)) return false;
    const bool linear = p->linear != NULL;
    // Reuse the texture of this size, or replace the one the last pane didn't use.
    unsigned slot = (r->pane_current + 1) % 2;
    for (unsigned i = 0; i < 2; i++) {
        const struct rediwm_linear_target *c = r->pane_targets[i];
        if (c && c->width == width && c->height == height && c->linear == linear) {
            slot = i;
            break;
        }
    }
    r->pane_current = slot;
    return begin_target(p, &r->pane_targets[slot], width, height, false);
}

bool rediwm_scene_pass_begin_card(struct wlr_render_pass *base, int width, int height) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed || p->redirected || width <= 0 || height <= 0 || width > 16384 || height > 16384 ||
            !pane_program(r)) return false;
    return begin_target(p, &r->card_target, width, height, true);
}

// Back to the buffer, with the pane program bound to what was just composed.
static const struct rediwm_linear_target *pane_draw_begin(struct pass *p) {
    struct rediwm_scene_renderer *r = p->renderer;
    p->redirected = false;
    p->targets_set = 0;
    scene_pass_target(p, p->linear, p->buffer->width, p->buffer->height);
    scene_pass_setup(p, &r->pane, (struct wlr_box){0}, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    const struct rediwm_linear_target *t = r->pane_source;
    if (t) scene_pass_sample_target(p, t, false);

    uniform_2f(&r->pane, r->pane.loc.target, p->buffer->width, p->buffer->height);
    if (t) uniform_2f(&r->pane, r->pane.loc.size, t->width, t->height);
    if (!t) p->failed = true;
    return t;
}

static void set_accent(struct pass *p, const float accent[4]) {
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->linear)
        uniform_4f(&r->pane, r->pane.loc.accent, powf(accent[0], 2.2f), powf(accent[1], 2.2f),
            powf(accent[2], 2.2f), accent[3]);
    else
        uniform_4fv(&r->pane, r->pane.loc.accent, 1, accent);
}

void rediwm_scene_pass_end_pane(struct wlr_render_pass *base, const float corners[4][2],
        const float weights[2], const float accent[4], const float border_growth[3], const float sample_rect[4],
        bool sharpen, const pixman_region32_t *damage) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    pane_draw_begin(p);
    uniform_2fv(&r->pane, r->pane.loc.corners, 4, &corners[0][0]);
    uniform_2fv(&r->pane, r->pane.loc.weights, 1, weights);
    uniform_1i(&r->pane, r->pane.loc.sharpen, sharpen);
    uniform_3fv(&r->pane, r->pane.loc.borderGrowth, 1, border_growth);
    uniform_4fv(&r->pane, r->pane.loc.sampleRect, 1, sample_rect);
    // The whole texture, as clamp-to-edge sampling reads it.
    uniform_4f(&r->pane, r->pane.loc.clampRect, 0, 0, 1, 1);
    uniform_4f(&r->pane, r->pane.loc.uvRect, 0, 0, 1, 1);
    uniform_1f(&r->pane, r->pane.loc.vanish, .5f);
    uniform_4f(&r->pane, r->pane.loc.card, 0, 0, 0, 1);
    uniform_2f(&r->pane, r->pane.loc.radius, 0, 0);
    uniform_1f(&r->pane, r->pane.loc.opacity, 1);
    set_accent(p, accent);
    scene_pass_draw(p, damage);
}

void rediwm_scene_pass_end_card(struct wlr_render_pass *base, const struct rediwm_pass_card *card,
        const pixman_region32_t *damage) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    const struct rediwm_linear_target *t = pane_draw_begin(p);
    if (!t || !t->width || !t->height) return;
    const float tw = t->width, th = t->height, uw = r->pane_used_w, uh = r->pane_used_h;
    uniform_2fv(&r->pane, r->pane.loc.corners, 4, &card->corners[0][0]);
    uniform_2fv(&r->pane, r->pane.loc.weights, 1, card->weights);
    uniform_1i(&r->pane, r->pane.loc.sharpen, 0);
    uniform_3f(&r->pane, r->pane.loc.borderGrowth, 0, 0, 0);
    uniform_4f(&r->pane, r->pane.loc.sampleRect, 0, 0, uw / tw, uh / th);
    // Half a texel in from the composed part: linear filtering must not reach
    // what an earlier, larger card left in the rest of the storage.
    uniform_4f(&r->pane, r->pane.loc.clampRect, .5f / tw, .5f / th, (uw - .5f) / tw, (uh - .5f) / th);
    uniform_4fv(&r->pane, r->pane.loc.uvRect, 1, card->uv_rect);
    uniform_1f(&r->pane, r->pane.loc.vanish, card->vanish);
    uniform_4f(&r->pane, r->pane.loc.card, 1, card->reflection[0], card->reflection[1], fmaxf(card->reflection[2], 1e-3f));
    uniform_2fv(&r->pane, r->pane.loc.radius, 1, card->radius);
    uniform_1f(&r->pane, r->pane.loc.opacity, card->opacity);
    set_accent(p, card->accent);
    scene_pass_draw(p, damage);
}
