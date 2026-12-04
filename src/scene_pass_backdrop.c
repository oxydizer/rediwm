// ---- Backdrops (stage 5b) -------------------------------------------------------
// Part of scene_pass.c.
#include "scene_pass_internal.h"

// 8-bit, or the renderer's FP16 format for a linear pass.
static void texture_storage(struct rediwm_scene_renderer *r, GLuint tex, bool linear, int w, int h) {
    glBindTexture(GL_TEXTURE_2D, tex);
    if (linear) glTexImage2D(GL_TEXTURE_2D, 0, r->half_internal, w, h, 0, GL_RGBA, r->half_type, NULL);
    else glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}
static bool attach(GLuint fbo, GLuint tex) {
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    return glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
}
// Two quarter-size scratch images shared by every effect, grown to the largest
// so far: what lies below the effect, and the horizontal blur pass. Linear
// passes have their own FP16 pair.
struct scratch { GLuint *prefix_tex, *prefix_fbo, *small_tex, *small_fbo; int *w, *h; };
static struct scratch scratch_of(struct rediwm_scene_renderer *r, bool linear) {
    if (linear) return (struct scratch){&r->lin_prefix_tex, &r->lin_prefix_fbo, &r->lin_small_tex,
        &r->lin_small_fbo, &r->lin_small_w, &r->lin_small_h};
    return (struct scratch){&r->prefix_tex, &r->prefix_fbo, &r->small_tex, &r->small_fbo, &r->small_w, &r->small_h};
}
static bool scratch(struct rediwm_scene_renderer *r, bool linear, int small_w, int small_h) {
    const struct scratch s = scratch_of(r, linear);
    if (!*s.prefix_tex) glGenTextures(1, s.prefix_tex);
    if (!*s.prefix_fbo) glGenFramebuffers(1, s.prefix_fbo);
    if (!*s.small_tex) glGenTextures(1, s.small_tex);
    if (!*s.small_fbo) glGenFramebuffers(1, s.small_fbo);
    if (small_w > *s.w || small_h > *s.h) {
        *s.w = small_w > *s.w ? small_w : *s.w;
        *s.h = small_h > *s.h ? small_h : *s.h;
        texture_storage(r, *s.prefix_tex, linear, *s.w, *s.h);
        texture_storage(r, *s.small_tex, linear, *s.w, *s.h);
        if (!attach(*s.prefix_fbo, *s.prefix_tex) || !attach(*s.small_fbo, *s.small_tex)) return false;
    }
    return true;
}
void rediwm_scene_renderer_destroy_backdrop(struct rediwm_scene_renderer *r, struct rediwm_backdrop *b) {
    if (!b) return;
    assert(!r->active);
    struct gl_state state;
    if (scene_pass_enter(r, &state)) {
        glDeleteTextures(1, &b->tex);
        glDeleteFramebuffers(1, &b->fbo);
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
    if (!scratch(r, linear, small_w, small_h)) { p->failed = true; return; }
    p->factor = factor;
    p->small_w = small_w;
    p->small_h = small_h;
    struct wlr_box buffer = {0, 0, p->buffer->width, p->buffer->height};
    if (!wlr_box_intersection(&p->valid, &region, &buffer)) { p->failed = true; return; }
    p->region = region;
    p->redirected = true;
    p->targets_set = 0;
    glBindFramebuffer(GL_FRAMEBUFFER, *scratch_of(r, linear).prefix_fbo);
    glViewport(0, 0, small_w, small_h);
    // Black where nothing is drawn, as the output is; the blur never reads
    // outside the buffer (see end_backdrop).
    glDisable(GL_SCISSOR_TEST);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}
void rediwm_scene_pass_end_backdrop(struct wlr_render_pass *base, struct rediwm_backdrop **out, float sigma) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (!p->redirected) { p->failed = true; return; }
    p->redirected = false;
    p->targets_set = 0;
    p->program = 0;
    p->blend_mode = -1;
    const GLuint target_fbo = pass_fbo(p);
    const bool linear = p->linear != NULL;
    const struct scratch s = scratch_of(r, linear);
    if (p->failed || !isfinite(sigma) || sigma <= 0 || sigma > 1024) {
        p->failed = true;
        glBindFramebuffer(GL_FRAMEBUFFER, target_fbo);
        glViewport(0, 0, p->buffer->width, p->buffer->height);
        return;
    }
    struct rediwm_backdrop *b = *out;
    if (!b) {
        b = calloc(1, sizeof(*b));
        if (!b) { p->failed = true; return; }
        glGenTextures(1, &b->tex);
        glGenFramebuffers(1, &b->fbo);
        *out = b;
    }
    const int small_w = p->small_w, small_h = p->small_h;
    if (b->width != small_w || b->height != small_h || b->linear != linear) {
        texture_storage(r, b->tex, linear, small_w, small_h);
        if (!attach(b->fbo, b->tex)) { p->failed = true; return; }
        b->width = small_w;
        b->height = small_h;
        b->linear = linear;
    }
    b->x = p->region.x;
    b->y = p->region.y;
    b->extent_w = small_w * p->factor;
    b->extent_h = small_h * p->factor;
    // Separable blur: horizontal into scratch, vertical into the backdrop. Only
    // what lies in the buffer is read: beyond it the edge is replicated.
    struct program *g = &r->blur;
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_BLEND);
    glActiveTexture(GL_TEXTURE0);
    glUseProgram(g->id);
    glUniform1i(g->sampler, 0);
    const float aw = *s.w, ah = *s.h;
    const float vx1 = (p->valid.x - p->region.x) / p->factor, vy1 = (p->valid.y - p->region.y) / p->factor;
    const float vx2 = fminf(small_w, (p->valid.x + p->valid.width - p->region.x) / p->factor);
    const float vy2 = fminf(small_h, (p->valid.y + p->valid.height - p->region.y) / p->factor);
    glUniform2f(g->src_scale, small_w / aw, small_h / ah);
    glUniform1f(g->sigma, sigma / p->factor);
    glBindFramebuffer(GL_FRAMEBUFFER, *s.small_fbo);
    glViewport(0, 0, small_w, small_h);
    glBindTexture(GL_TEXTURE_2D, *s.prefix_tex);
    glUniform2f(g->step_uv, 1.f / aw, 0);
    glUniform4f(g->limits, (vx1 + .5f) / aw, (vy1 + .5f) / ah, (vx2 - .5f) / aw, (vy2 - .5f) / ah);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glBindFramebuffer(GL_FRAMEBUFFER, b->fbo);
    glBindTexture(GL_TEXTURE_2D, *s.small_tex);
    glUniform2f(g->step_uv, 0, 1.f / ah);
    glUniform4f(g->limits, .5f / aw, (vy1 + .5f) / ah, (small_w - .5f) / aw, (vy2 - .5f) / ah);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glBindFramebuffer(GL_FRAMEBUFFER, target_fbo);
    glViewport(0, 0, p->buffer->width, p->buffer->height);
}
void rediwm_scene_pass_add_backdrop(struct wlr_render_pass *base, const struct rediwm_pass_shape *shape,
        struct wlr_box box, const struct rediwm_pass_backdrop *o) {
    struct pass *p = owned_pass(base);
    struct program *g = shaped_for(p->renderer, shape, false, p->linear != NULL);
    if (p->failed || (o->clip && !pixman_region32_not_empty(o->clip))) return;
    const struct rediwm_backdrop *b = o->backdrop;
    // A blur holds the encoding of the pass that took it.
    if (!g->id || !shape_usable(shape) || !b || !b->width || b->linear != (p->linear != NULL) || !isfinite(o->saturation) ||
            !isfinite(o->opacity) || !isfinite(o->front_opacity)) {
        p->failed = true;
        return;
    }
    struct wlr_gles2_texture_attribs front = {0};
    if (o->front) {
        if (!wlr_texture_is_gles2(o->front) || o->front_box.width <= 0 || o->front_box.height <= 0) {
            p->failed = true;
            return;
        }
        wlr_gles2_texture_get_attribs(o->front, &front);
    }
    const bool has_front = o->front && front.target == GL_TEXTURE_2D;
    scene_pass_setup(p, g, box, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    struct rediwm_pass_shape bare = *shape; // the ring belongs to the surface over it
    bare.border = 0;
    scene_pass_set_shape(p, g, &bare);
    glUniform1f(g->mode, 3.f);
    glUniform1f(g->alpha, o->opacity);
    glUniform1f(g->saturation, o->saturation);
    glUniform4f(g->bmap, shape->box.x - b->x, shape->box.y - b->y, 1.f / b->extent_w, 1.f / b->extent_h);
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, has_front ? front.tex : 0);
    if (has_front) {
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    }
    glUniform1f(g->has_front, has_front ? 1.f : 0.f);
    glUniform1f(g->front_alpha, o->front_opacity);
    glUniform4f(g->fmap, shape->box.x - o->front_box.x, shape->box.y - o->front_box.y,
        has_front ? 1.f / o->front_box.width : 0, has_front ? 1.f / o->front_box.height : 0);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, b->tex);
    glUniform1i(g->sampler, 0);
    apply_dim(p, g);
    scene_pass_draw(p, o->clip);
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, 0);
    glActiveTexture(GL_TEXTURE0);
}

// Pane UVs interpolate in homogeneous space, so a line across a window
// remains straight across its titlebar, client buffer and subsurfaces.
// `uvRect` gives the UVs at the quad's corners: (0, 0, 1, 1) for a pane; a
// cover-flow card's quad reaches a little past the card on every side, for its
// antialiased edge, and down over its reflection.
static const char pane_vertex[] =
    "attribute vec2 position; uniform vec2 target; uniform vec2 corners[4];"
    "uniform vec2 weights; uniform vec4 uvRect; varying highp vec2 uv; varying highp vec3 steps;"
    "void main(){ uv=mix(uvRect.xy,uvRect.zw,position);"
    // UV gradients at the left edge, in pixels across and down the pane.
    // Its edges stay vertical in pane space, including on rotated outputs.
    "float width=length(.5*((corners[1]-corners[0])+(corners[3]-corners[2])));"
    "float ratio=weights.x/weights.y;"
    "steps=vec3((uvRect.z-uvRect.x)*ratio/width,(ratio-1.)/width,"
    "(uvRect.w-uvRect.y)/length(corners[2]-corners[0]));"
    "vec2 pt=mix(mix(corners[0],corners[1],position.x),"
    "mix(corners[2],corners[3],position.x),position.y);"
    "float w=mix(weights.x,weights.y,position.x);"
    "gl_Position=vec4((2.*pt/target-1.)*w,0.,w); }";
// A pane shows a full-resolution workspace in fewer pixels: toward a side
// pane's fold, several texels fall into one pixel across. Average the projected
// pixel footprint to retain thin strokes. On the sides, recover local stroke
// contrast across the fold with the two half-pixel bands just outside that
// footprint. Sample them at the same density so they don't alias fine text.
//
// A card (`card.x` set) has no fold border. Its edge, rounded corners included,
// is antialiased by the fraction of the pixel it covers, measured in screen
// pixels through the same gradients; below it (`uv.y` past 1 and the gap
// `card.z`) the card is mirrored, at `card.y` opacity fading out over `card.w`.
// `vanish` is the row that eye level crosses: rows shear away from it.
static const char pane_fragment[] =
    "#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#else\nprecision mediump float;\n#endif\n"
    "uniform sampler2D tex; uniform vec4 accent; uniform vec2 size; uniform vec3 borderGrowth;"
    "uniform bool sharpen; uniform vec4 sampleRect; uniform vec4 clampRect; uniform float vanish;"
    "uniform vec4 card; uniform vec2 radius; uniform float opacity;"
    "varying vec2 uv; varying vec3 steps;"
    "void main(){ float w=1./gl_FragCoord.w;"
    "bool isCard=card.x>0.;"
    "bool mirror=isCard && uv.y>1.+.5*card.z;"
    "vec2 at=vec2(uv.x,mirror?2.+card.z-uv.y:uv.y);"
    "vec2 dx=vec2(steps.x*w*w,(vanish-uv.y)*steps.y*w),dy=vec2(0.,steps.z*w);"
    "vec2 pixel=vec2(dx.x,length(vec2(dx.y,dy.y)));"
    "if(mirror){ dx.y=-dx.y; dy.y=-dy.y; }"
    "vec2 sampleUv=sampleRect.xy+at*sampleRect.zw;"
    "dx*=sampleRect.zw; dy*=sampleRect.zw;"
    "float nx=clamp(ceil(length(dx*size)),1.,8.),ny=clamp(ceil(length(dy*size)),1.,8.);"
    // An even column count puts equally many samples in each outer band.
    "if(sharpen) nx=2.*ceil(.5*nx);"
    // Samples stay inside the shown part: a card's texture is shared storage.
    "vec4 c=vec4(0.),surround=vec4(0.),lo=texture2D(tex,clamp(sampleUv,clampRect.xy,clampRect.zw)),hi=lo;"
    "for(int i=0;i<8;i++){ if(float(i)>=nx) break;"
    "for(int j=0;j<8;j++){ if(float(j)>=ny) break;"
    "float x=(float(i)+.5)/nx-.5;"
    "vec2 pos=sampleUv+dx*x+dy*((float(j)+.5)/ny-.5);"
    "vec4 s=texture2D(tex,clamp(pos,clampRect.xy,clampRect.zw)); c+=s;"
    "if(sharpen){"
    " vec4 outer=texture2D(tex,clamp(pos+.5*sign(x)*dx,clampRect.xy,clampRect.zw)); surround+=outer;"
    " lo=min(lo,vec4(s.rgb,min(s.a,outer.a)));"
    " hi=max(hi,vec4(s.rgb,max(s.a,outer.a))); } } }"
    "c/=nx*ny;"
    // Sharpen brightness only, to avoid amplifying subpixel font colors.
    // Clamp to the source range and keep coverage edges and HDR values intact.
    "if(sharpen && lo.a==hi.a){"
    " float detail=dot(c.rgb-surround.rgb/(nx*ny),vec3(.2126,.7152,.0722));"
    " c.rgb=clamp(c.rgb+.6*detail,lo.rgb,hi.rgb); }"
    "pixel=max(pixel,vec2(.000001));"
    "if(!isCard){"
    " float side=min(uv.x/pixel.x-borderGrowth.x,(1.-uv.x)/pixel.x-borderGrowth.y);"
    " float edge=min(side,min(uv.y,1.-uv.y)/pixel.y-borderGrowth.z);"
    " gl_FragColor=mix(c,vec4(accent.rgb,1.),"
    " accent.a*(1.-smoothstep(1.,2.,edge)));"
    "} else {"
    // Signed distance to the card's rounded outline in screen pixels (positive
    // outside). Corners are ellipses in card space, as perspective shows them.
    " float lv=mirror?uv.y-1.-card.z:uv.y;"
    " vec2 a=vec2(min(uv.x,1.-uv.x),min(lv,1.-lv))/pixel;"
    " vec2 r=max(radius/pixel,vec2(.0001)),q=r-a; float d;"
    " if(q.x>0. && q.y>0.){ vec2 n=q/r; float k=length(n); d=(k-1.)*k/length(n/r); }"
    " else d=-min(a.x,a.y);"
    " c=mix(c,vec4(accent.rgb,1.),accent.a*(1.-smoothstep(1.5,2.5,-d)));"
    " float cover=clamp(.5-d,0.,1.)*opacity;"
    " if(mirror){ float f=clamp(1.-lv/card.w,0.,1.); cover*=card.y*f*f; }"
    " gl_FragColor=c*cover; } }";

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
    if (!scene_pass_program_init(&r->pane, PROGRAM_BIT_NONE, pane_vertex, "", pane_fragment)) return false;
    r->pane_corners = glGetUniformLocation(r->pane.id, "corners[0]");
    r->pane_weights = glGetUniformLocation(r->pane.id, "weights");
    r->pane_accent = glGetUniformLocation(r->pane.id, "accent");
    r->pane_size = glGetUniformLocation(r->pane.id, "size");
    r->pane_sharpen = glGetUniformLocation(r->pane.id, "sharpen");
    r->pane_border_growth = glGetUniformLocation(r->pane.id, "borderGrowth");
    r->pane_sample_rect = glGetUniformLocation(r->pane.id, "sampleRect");
    r->pane_clamp_rect = glGetUniformLocation(r->pane.id, "clampRect");
    r->pane_uv_rect = glGetUniformLocation(r->pane.id, "uvRect");
    r->pane_vanish = glGetUniformLocation(r->pane.id, "vanish");
    r->pane_card = glGetUniformLocation(r->pane.id, "card");
    r->pane_radius = glGetUniformLocation(r->pane.id, "radius");
    r->pane_opacity = glGetUniformLocation(r->pane.id, "opacity");
    return true;
}

// Redirects the pass into `*slot`, `width`×`height` of it from its origin.
// `grow` keeps larger storage (a card's texture serves every card in turn);
// otherwise the storage is exactly that size.
static bool begin_target(struct pass *p, struct rediwm_linear_target **slot, bool *slot_linear,
        int width, int height, bool grow) {
    struct rediwm_scene_renderer *r = p->renderer;
    const bool linear = p->linear != NULL;
    struct rediwm_linear_target *t = *slot;
    if (!t) {
        *slot = t = calloc(1, sizeof(*t));
        if (!t) return false;
        glGenTextures(1, &t->tex);
        glGenFramebuffers(1, &t->fbo);
    }
    const bool keep = grow && *slot_linear == linear;
    const int w = keep && t->width > width ? t->width : width;
    const int h = keep && t->height > height ? t->height : height;
    if (t->width != w || t->height != h || *slot_linear != linear) {
        glActiveTexture(GL_TEXTURE0);
        texture_storage(r, t->tex, linear, w, h);
        if (!attach(t->fbo, t->tex)) {
            t->width = 0;
            glBindFramebuffer(GL_FRAMEBUFFER, pass_fbo(p));
            return false;
        }
        t->width = w;
        t->height = h;
        *slot_linear = linear;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
    glViewport(0, 0, width, height);
    glDisable(GL_SCISSOR_TEST);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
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
        if (c && c->width == width && c->height == height && r->pane_linear[i] == linear) {
            slot = i;
            break;
        }
    }
    r->pane_current = slot;
    return begin_target(p, &r->pane_targets[slot], &r->pane_linear[slot], width, height, false);
}

bool rediwm_scene_pass_begin_card(struct wlr_render_pass *base, int width, int height) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed || p->redirected || width <= 0 || height <= 0 || width > 16384 || height > 16384 ||
            !pane_program(r)) return false;
    return begin_target(p, &r->card_target, &r->card_linear, width, height, true);
}

// Back to the buffer, with the pane program bound to what was just composed.
static const struct rediwm_linear_target *pane_draw_begin(struct pass *p) {
    struct rediwm_scene_renderer *r = p->renderer;
    p->redirected = false;
    p->targets_set = 0;
    glBindFramebuffer(GL_FRAMEBUFFER, pass_fbo(p));
    glViewport(0, 0, p->buffer->width, p->buffer->height);
    scene_pass_setup(p, &r->pane, (struct wlr_box){0}, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    const struct rediwm_linear_target *t = r->pane_source;
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, t ? t->tex : 0);
    glUniform1i(r->pane.sampler, 0);
    glUniform2f(r->pane.target, p->buffer->width, p->buffer->height);
    if (t) glUniform2f(r->pane_size, t->width, t->height);
    if (!t) p->failed = true;
    return t;
}

static void set_accent(struct pass *p, const float accent[4]) {
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->linear)
        glUniform4f(r->pane_accent, powf(accent[0], 2.2f), powf(accent[1], 2.2f),
            powf(accent[2], 2.2f), accent[3]);
    else
        glUniform4fv(r->pane_accent, 1, accent);
}

void rediwm_scene_pass_end_pane(struct wlr_render_pass *base, const float corners[4][2],
        const float weights[2], const float accent[4], const float border_growth[3], const float sample_rect[4],
        bool sharpen, const pixman_region32_t *damage) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    pane_draw_begin(p);
    glUniform2fv(r->pane_corners, 4, &corners[0][0]);
    glUniform2fv(r->pane_weights, 1, weights);
    glUniform1i(r->pane_sharpen, sharpen);
    glUniform3fv(r->pane_border_growth, 1, border_growth);
    glUniform4fv(r->pane_sample_rect, 1, sample_rect);
    // The whole texture, as clamp-to-edge sampling reads it.
    glUniform4f(r->pane_clamp_rect, 0, 0, 1, 1);
    glUniform4f(r->pane_uv_rect, 0, 0, 1, 1);
    glUniform1f(r->pane_vanish, .5f);
    glUniform4f(r->pane_card, 0, 0, 0, 1);
    glUniform2f(r->pane_radius, 0, 0);
    glUniform1f(r->pane_opacity, 1);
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
    glUniform2fv(r->pane_corners, 4, &card->corners[0][0]);
    glUniform2fv(r->pane_weights, 1, card->weights);
    glUniform1i(r->pane_sharpen, 0);
    glUniform3f(r->pane_border_growth, 0, 0, 0);
    glUniform4f(r->pane_sample_rect, 0, 0, uw / tw, uh / th);
    // Half a texel in from the composed part: linear filtering must not reach
    // what an earlier, larger card left in the rest of the storage.
    glUniform4f(r->pane_clamp_rect, .5f / tw, .5f / th, (uw - .5f) / tw, (uh - .5f) / th);
    glUniform4fv(r->pane_uv_rect, 1, card->uv_rect);
    glUniform1f(r->pane_vanish, card->vanish);
    glUniform4f(r->pane_card, 1, card->reflection[0], card->reflection[1], fmaxf(card->reflection[2], 1e-3f));
    glUniform2fv(r->pane_radius, 1, card->radius);
    glUniform1f(r->pane_opacity, card->opacity);
    set_accent(p, card->accent);
    scene_pass_draw(p, damage);
}
