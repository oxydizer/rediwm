// The owned pass and its draws: rects, textures, shapes, shadows and the dim.
// Part of scene_pass.c.
#include "scene_pass_internal.h"
#include "node.h"

void scene_pass_bind(struct pass *p, struct program *program, enum wlr_render_blend_mode blend) {
    p->bound = program;
    if (p->vk) scene_vk.reset_samples(p->vk);
    else {
        if (p->program != program->id) glUseProgram(program->id);
        if (p->blend_mode != (int)blend) (blend == WLR_RENDER_BLEND_MODE_NONE ? glDisable : glEnable)(GL_BLEND);
    }
    p->program = program->id;
    p->blend_mode = blend;
}
void scene_pass_setup(struct pass *p, struct program *program, struct wlr_box box,
        enum wlr_render_blend_mode blend) {
    scene_pass_bind(p, program, blend);
    // A linear pass has handed its image to the buffer: nothing more lands there.
    // The caller's uniforms still go to this program; scene_pass_draw skips the draw.
    if (p->encoded) p->failed = true;
    if (!(p->targets_set & program->bit)) {
        if (p->redirected) uniform_2f(program, program->loc.target, p->small_w * p->factor, p->small_h * p->factor);
        else uniform_2f(program, program->loc.target, p->buffer->width, p->buffer->height);
        p->targets_set |= program->bit;
    }
    if (p->redirected) {
        box.x -= p->region.x;
        box.y -= p->region.y;
    }
    uniform_4f(program, program->loc.dst, box.x, box.y, box.width, box.height);
}
void scene_pass_mesh(struct pass *p, const pixman_region32_t *clip, const float *vertices, unsigned count) {
    if (p->failed) return;
    if (p->vk) {
        p->failed = !scene_vk.draw(p, clip, vertices, count);
        return;
    }
    if (!clip) {
        glDisable(GL_SCISSOR_TEST);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, count);
        return;
    }
    int n;
    const pixman_box32_t *boxes = pixman_region32_rectangles((pixman_region32_t *)clip, &n);
    glEnable(GL_SCISSOR_TEST);
    for (int i = 0; i < n; i++) {
        const struct wlr_box scissor = scene_pass_scissor(p, boxes[i]);
        glScissor(scissor.x, scissor.y, scissor.width, scissor.height);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, count);
    }
}
void scene_pass_draw(struct pass *p, const pixman_region32_t *clip) {
    scene_pass_mesh(p, clip, positions, 4);
}
void scene_pass_set_shape(const struct pass *p, struct program *g, const struct rediwm_pass_shape *s) {
    const bool liquid = s->liquid[0][2] > 0;
    uniform_1f(g, g->loc.use_shape, liquid ? 2.f : 1.f);
    if (liquid) uniform_4fv(g, g->loc.liquid, 4, s->liquid[0]);
    if (p->redirected) uniform_2f(g, g->loc.origin, s->box.x - p->region.x, s->box.y - p->region.y);
    else uniform_2f(g, g->loc.origin, s->box.x, s->box.y);
    uniform_2f(g, g->loc.size, s->box.width, s->box.height);
    uniform_4f(g, g->loc.radii, s->radii[0], s->radii[1], s->radii[2], s->radii[3]);
    uniform_4fv(g, g->loc.cloth_edge, 1, s->cloth_edge);
    const bool sector = s->sector.radii[1] > 0;
    if (g->loc.sector_map.location >= 0) uniform_2f(g, g->loc.sector_map, s->sector_texture_height, s->sector_texture_flip);
    if (g->loc.sector_rect.location >= 0) uniform_4fv(g, g->loc.sector_rect, 1, s->sector_texture_rect);
    if (g->loc.npoly.location >= 0) uniform_1f(g, g->loc.npoly, sector ? -1.f : (float)s->poly_count);
    if (sector && g->loc.poly.location >= 0) {
        const float payload[4][2] = {
            {s->sector.center[0], s->sector.center[1]},
            {s->sector.radii[0], s->sector.radii[1]},
            {s->sector.axis[0], s->sector.axis[1]},
            {s->sector.half_angle[0], s->sector.half_angle[1]},
        };
        uniform_2fv(g, g->loc.poly, 4, &payload[0][0]);
    } else if (s->poly_count && g->loc.poly.location >= 0) {
        // The walk closes the outline on a copy of the first vertex.
        float v[REDIWM_PASS_POLY_MAX + 1][2];
        memcpy(v, s->poly, sizeof(float) * 2 * s->poly_count);
        v[s->poly_count][0] = v[0][0];
        v[s->poly_count][1] = v[0][1];
        uniform_2fv(g, g->loc.poly, s->poly_count + 1, &v[0][0]);
    }
    uniform_1f(g, g->loc.border, s->border);
    uniform_4f(g, g->loc.bcolor, s->border_color[0], s->border_color[1], s->border_color[2],
        s->border_color[3]);
    uniform_4f(g, g->loc.glow, s->glow_center[0], s->glow_center[1], s->glow_radius, s->glow_depth);
    uniform_4f(g, g->loc.gcolor, s->glow_color[0], s->glow_color[1], s->glow_color[2], s->glow_color[3]);
}
static void add_rect(struct wlr_render_pass *base, const struct wlr_render_rect_options *o) {
    struct pass *p = wl_container_of(base, p, base);
    if (p->failed || (o->clip && !pixman_region32_not_empty(o->clip))) return;
    struct wlr_box box;
    wlr_render_rect_options_get_box(o, p->buffer, &box);
    struct program *g = scene_pass_color_program(p, NULL, false);
    if (!g->id) { p->failed = true; return; }
    scene_pass_setup(p, g, box, o->blend_mode);
    scene_pass_color_uniform(p, g);
    uniform_4f(g, g->loc.color, o->color.r, o->color.g, o->color.b, o->color.a);
    uniform_1f(g, g->loc.mode, 1.f);
    uniform_1f(g, g->loc.use_shape, 0.f);
    apply_dim(p, g);
    scene_pass_draw(p, o->clip);
}
static void rect_shaped(struct pass *p, const struct wlr_render_rect_options *o,
        const struct rediwm_pass_shape *shape) {
    struct program *g = scene_pass_color_program(p, shape, false);
    if (p->failed || (o->clip && !pixman_region32_not_empty(o->clip))) return;
    if (!g->id || !shape_usable(shape)) { p->failed = true; return; }
    struct wlr_box box;
    wlr_render_rect_options_get_box(o, p->buffer, &box);
    scene_pass_setup(p, g, box, o->blend_mode);
    scene_pass_color_uniform(p, g);
    uniform_4f(g, g->loc.color, o->color.r, o->color.g, o->color.b, o->color.a);
    uniform_1f(g, g->loc.mode, 1.f);
    scene_pass_set_shape(p, g, shape);
    apply_dim(p, g);
    scene_pass_draw(p, o->clip);
}
static bool wait_point(struct pass *p, struct wlr_drm_syncobj_timeline *timeline, uint64_t point) {
    if (!timeline) return true;
    struct rediwm_scene_renderer *r = p->renderer;
    if (!r->has_sync) return false;
    int fd = wlr_drm_syncobj_timeline_export_sync_file(timeline, point);
    if (fd < 0) return false;
    EGLint attrs[] = {EGL_SYNC_NATIVE_FENCE_FD_ANDROID, fd, EGL_NONE};
    EGLSyncKHR sync = r->create_sync(p->state.display, EGL_SYNC_NATIVE_FENCE_ANDROID, attrs);
    if (sync == EGL_NO_SYNC_KHR) { close(fd); return false; }
    // EGL owns the fd after a successful import. GPU wait, never a CPU poll.
    bool ok = r->wait_sync(p->state.display, sync, 0) == EGL_TRUE;
    r->destroy_sync(p->state.display, sync);
    return ok;
}
// D3.6: whether REDIWM_D3_CONTRAST_MEAN keeps the D3.5 arithmetic-mean
// decision (mode 7) in place of the median for native A/B comparison, and
// which stratified grid REDIWM_D3_CONTRAST_GRID names for D3.6b (3x3 as
// mode 9, 5x3 as mode 11; the five-point layout is the default). Both are
// read once per process, like the D3.5d experiments; the build is
// byte-identical in behavior with them unset. The mean baseline is the
// D3.5 control and takes precedence over a grid.
static bool contrast_mean_baseline(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *value = getenv("REDIWM_D3_CONTRAST_MEAN");
        cached = value && value[0] == '1' && value[1] == 0;
        if (cached)
            wlr_log(WLR_INFO, "D3 contrast: arithmetic-mean baseline active (median decision off)");
    }
    return cached != 0;
}
static int contrast_grid(void) {
    static int cached = -1;
    if (cached < 0) {
        cached = 0;
        const char *value = getenv("REDIWM_D3_CONTRAST_GRID");
        if (value && strcmp(value, "3x3") == 0) cached = 1;
        else if (value && strcmp(value, "5x3") == 0) cached = 2;
        else if (value && *value)
            wlr_log(WLR_INFO, "D3 contrast: ignoring unknown grid '%s' (want 3x3 or 5x3)", value);
        if (cached == 1) wlr_log(WLR_INFO, "D3 contrast: 3x3 stratified grid active");
        if (cached == 2) wlr_log(WLR_INFO, "D3 contrast: 5x3 stratified grid active");
    }
    return cached;
}
// Whether the contrast's blur can choose the color of a draw at `dst` in this pass.
// Anything else draws the texture as it is (rediwm_scene_pass_add_texture_contrast).
static bool contrast_usable(const struct pass *p, const struct rediwm_pass_contrast *contrast, struct wlr_box dst) {
    const struct rediwm_backdrop *b = contrast ? contrast->backdrop : NULL;
    if (!b || p->redirected || !b->image.width || (p->vk ? !b->image.vk : !b->image.tex)) return false;
    if (b->image.linear != (p->linear != NULL)) return false;
    if (!(b->extent_w > 0) || !(b->extent_h > 0)) return false;
    return dst.width > 0 && dst.height > 0 && dst.x >= b->x && dst.y >= b->y &&
        dst.x + dst.width <= b->x + b->extent_w && dst.y + dst.height <= b->y + b->extent_h;
}
static void texture_draw(struct pass *p, const struct wlr_render_texture_options *o,
        const struct wlr_gles2_texture_attribs *gl, const struct rediwm_pass_shape *shape,
        const struct rediwm_wallpaper_fog *fog, const struct rediwm_pass_contrast *contrast) {
    const bool external = gl && gl->target == GL_TEXTURE_EXTERNAL_OES;
    struct program *program = !gl || gl->target == GL_TEXTURE_2D || external ? scene_pass_color_program(p, shape, external) : NULL;
    if (!program || !program->id || (shape && !shape_usable(shape))) { p->failed = true; return; }
    struct wlr_box dst;
    struct wlr_fbox src;
    wlr_render_texture_options_get_dst_box(o, &dst);
    wlr_render_texture_options_get_src_box(o, &src);
    scene_pass_setup(p, program, dst, o->blend_mode);
    scene_pass_color_uniform(p, program);
    if (p->vk) {
        if (!scene_vk.texture(p->vk, 0, o->texture, p->source, o->wait_timeline, o->wait_point,
                o->filter_mode == WLR_SCALE_FILTER_NEAREST)) { p->failed = true; return; }
    } else {
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(gl->target, gl->tex);
        GLint filter = o->filter_mode == WLR_SCALE_FILTER_NEAREST ? GL_NEAREST : GL_LINEAR;
        glTexParameteri(gl->target, GL_TEXTURE_MIN_FILTER, filter);
        glTexParameteri(gl->target, GL_TEXTURE_MAG_FILTER, filter);
    }
    uniform_1f(program, program->loc.alpha, wlr_render_texture_options_get_alpha(o));
    uniform_1f(program, program->loc.opaque, !(gl ? gl->has_alpha : scene_vk.has_alpha(o->texture)));
    GLfloat uv[8];
    if (!scene_texture_coords(o, &src, shape, uv)) { p->failed = true; return; }
    const bool polar = shape && shape->sector_texture_height > 0;
    uniform_4fv(program, program->loc.coords, 2, uv);
    if (polar && program->loc.sector_coords.location >= 0) uniform_4fv(program, program->loc.sector_coords, 2, uv);
    if (contrast) {
        // A fill is premultiplied, so no channel exceeds its alpha.
        const float *u = contrast->under;
        bool fill_ok = u[3] >= 0 && u[3] <= 1;
        for (int i = 0; i < 4; i++) fill_ok = fill_ok && isfinite(u[i]) && u[i] >= 0 && u[i] <= u[3] + 1e-4f;
        if (!fill_ok) { p->failed = true; return; }
    }
    const bool requested = contrast != NULL;
    const char *trace = requested ? getenv("REDIWM_D3_GPU") : NULL;
    const bool diagnostic = trace && strcmp(trace, "1") == 0 && !p->vk;
    const struct rediwm_backdrop *candidate = requested ? contrast->backdrop : NULL;
    if (!contrast_usable(p, contrast, dst)) contrast = NULL;
    if (diagnostic) {
        wlr_log(WLR_INFO, "D3_GPU usable=%d dst=%d,%d,%d,%d tex=%u image=%d,%d origin=%d,%d extent=%g,%g linear=%d pass_linear=%d redirected=%d",
            contrast != NULL, dst.x, dst.y, dst.width, dst.height,
            candidate ? candidate->image.tex : 0, candidate ? candidate->image.width : 0,
            candidate ? candidate->image.height : 0, candidate ? candidate->x : 0,
            candidate ? candidate->y : 0, candidate ? candidate->extent_w : 0.,
            candidate ? candidate->extent_h : 0., candidate ? candidate->image.linear : 0,
            p->linear != NULL, p->redirected);
    }
    // 4 decides by the median of the five taps, 5 is its diagnostic grayscale;
    // 7/8 are the mean baseline's pair while REDIWM_D3_CONTRAST_MEAN is set;
    // 9/10 and 11/12 are the D3.6b grids while REDIWM_D3_CONTRAST_GRID names
    // one (the mean baseline is the control and wins over a grid).
    const bool mean = contrast != NULL && !p->vk && contrast_mean_baseline();
    const int grid = contrast != NULL && !p->vk && !mean ? contrast_grid() : 0;
    const float (*smoke)[4] = p->source ? p->source->smoke : NULL;
    if (smoke) uniform_4fv(program, program->loc.smoke, 21, smoke[0]);
    uniform_1f(program, program->loc.mode, smoke ? -2.f : fog ? -1.f
        : !contrast ? (diagnostic ? 6.f : 0.f)
        : mean ? (diagnostic ? 8.f : 7.f)
        : grid == 1 ? (diagnostic ? 10.f : 9.f)
        : grid == 2 ? (diagnostic ? 12.f : 11.f)
        : (diagnostic ? 5.f : 4.f));
    const struct rediwm_backdrop *blur = contrast ? contrast->backdrop : NULL;
    if (contrast) {
        // dst as the backdrop's own corner and extent measure it (device pixels).
        uniform_4f(program, program->loc.bmap, dst.x - blur->x, dst.y - blur->y,
            1.f / blur->extent_w, 1.f / blur->extent_h);
        uniform_4f(program, program->loc.fmap, dst.width, dst.height, 0, 0);
        // Texture modes compute `color` and overwrite it: mode 4 reads the fill there.
        uniform_4f(program, program->loc.color, contrast->under[0], contrast->under[1],
            contrast->under[2], contrast->under[3]);
        if (p->vk) {
            if (!scene_vk.sample(p->vk, 1, blur->image.vk, false)) {
                p->failed = true;
                return;
            }
        } else {
            glActiveTexture(GL_TEXTURE1);
            glBindTexture(GL_TEXTURE_2D, blur->image.tex);
            glActiveTexture(GL_TEXTURE0);
        }
    }
    if (fog) {
        const int waves = sizeof(fog->ripples) / sizeof(fog->ripples[0]);
        uniform_4fv(program, program->loc.ripples, waves, &fog->ripples[0][0]);
        uniform_4fv(program, program->loc.wave_frames, waves, &fog->wave_frames[0][0]);
        uniform_4fv(program, program->loc.wave_light, 1, fog->wave_light);
        uniform_2f(program, program->loc.wall_extent, fog->extent[0], fog->extent[1]);
        uniform_1f(program, program->loc.fog_phase, fog->phase);
        uniform_4f(program, program->loc.fog_wake, fog->center[0], fog->center[1],
            fog->displacement[0], fog->displacement[1]);
    }
    if (shape) scene_pass_set_shape(p, program, shape);
    else uniform_1f(program, program->loc.use_shape, 0.f);
    apply_dim(p, program);
    scene_pass_draw(p, o->clip);
    if (contrast && !p->vk) {
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE0);
    }
}
static void texture_add(struct wlr_render_pass *base, const struct wlr_render_texture_options *o,
        const struct rediwm_pass_shape *shape, const struct rediwm_wallpaper_fog *fog,
        const struct rediwm_pass_contrast *contrast) {
    struct pass *p = wl_container_of(base, p, base);
    if (p->failed || (o->clip && !pixman_region32_not_empty(o->clip))) return;
    if (p->vk) {
        if (o->texture->renderer != p->renderer->renderer) { p->failed = true; return; }
        texture_draw(p, o, NULL, shape, fog, contrast);
        return;
    }
    if (!wlr_texture_is_gles2(o->texture) || o->texture->renderer != p->renderer->renderer ||
            !wait_point(p, o->wait_timeline, o->wait_point)) {
        p->failed = true;
        return;
    }
    struct wlr_gles2_texture_attribs a;
    wlr_gles2_texture_get_attribs(o->texture, &a);
    if (p->source && !scene_pass_yuv_texture(p, &a) && !p->renderer->yuv_warned) {
        wlr_log(WLR_ERROR, "Cannot import declared YCbCr representation; using driver-default conversion");
        p->renderer->yuv_warned = true;
    }
    texture_draw(p, o, &a, shape, fog, contrast);
}
static void add_texture(struct wlr_render_pass *base, const struct wlr_render_texture_options *o) {
    texture_add(base, o, NULL, NULL, NULL);
}
static bool submit(struct wlr_render_pass *base) {
    struct pass *p = wl_container_of(base, p, base);
    struct rediwm_scene_renderer *r = p->renderer;
    bool ok = !p->failed;
    if (p->vk) {
        ok = scene_vk.submit(p);
        wlr_drm_syncobj_timeline_unref(p->signal_timeline);
        goto done;
    }
    if (p->signal_timeline) {
        EGLSyncKHR sync = r->create_sync(p->state.display, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
        if (sync == EGL_NO_SYNC_KHR) {
            ok = false;
        } else {
            glFlush();
            int fd = r->dup_fence(p->state.display, sync);
            r->destroy_sync(p->state.display, sync);
            if (fd < 0) ok = false;
            else {
                ok = wlr_drm_syncobj_timeline_import_sync_file(p->signal_timeline, p->signal_point, fd) && ok;
                close(fd);
            }
        }
        wlr_drm_syncobj_timeline_unref(p->signal_timeline);
    } else {
        glFlush();
    }
    // Failed submissions must not leave untracked reads in flight: callers
    // register release points only after success (see explicit_sync.c).
    if (!ok) glFinish();
    if (p->yuv_texture) glDeleteTextures(1, &p->yuv_texture);
    scene_pass_leave(r, &p->state);
done:
    wlr_buffer_unlock(p->buffer);
    r->active = false;
    free(p);
    return ok;
}
const struct wlr_render_pass_impl scene_pass_impl = {
    .submit = submit, .add_rect = add_rect, .add_texture = add_texture,
};
struct wlr_render_pass *rediwm_scene_pass_begin(struct rediwm_scene_renderer *r,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    if (r->active || rediwm_scene_renderer_busy(r) || (options && (options->timer || options->color_transform ||
            (options->signal_timeline && !r->has_sync)))) return NULL;
    struct pass *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    GLuint fbo = 0;
    if (r->vk) {
        p->vk = scene_vk.begin(r->vk, buffer);
        if (!p->vk) { free(p); return NULL; }
    } else {
        if (!scene_pass_enter(r, &p->state)) { free(p); return NULL; }
        fbo = wlr_gles2_renderer_get_buffer_fbo(r->renderer, buffer);
        if (!fbo) { scene_pass_leave(r, &p->state); free(p); return NULL; }
    }
    p->renderer = r;
    p->sdr_white = 203.f;
    p->buffer = wlr_buffer_lock(buffer);
    if (options && options->signal_timeline) {
        p->signal_timeline = wlr_drm_syncobj_timeline_ref(options->signal_timeline);
        p->signal_point = options->signal_point;
    }
    if (!p->vk) {
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glViewport(0, 0, buffer->width, buffer->height);
        glBlendEquation(GL_FUNC_ADD);
        glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        if (r->has_vao) {
            r->bind_vertex_array(r->vertex_array);
        } else {
            glBindBuffer(GL_ARRAY_BUFFER, 0);
            glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, positions);
            glEnableVertexAttribArray(0);
        }
    }
    p->blend_mode = -1;
    r->active = true;
    wlr_render_pass_init(&p->base, &scene_pass_impl);
    return &p->base;
}

void rediwm_scene_pass_add_rect_shaped(struct wlr_render_pass *base,
        const struct wlr_render_rect_options *o, const struct rediwm_pass_shape *shape) {
    rect_shaped(owned_pass(base), o, shape);
}
void rediwm_scene_pass_add_texture_shaped(struct wlr_render_pass *base,
        const struct wlr_render_texture_options *o, const struct rediwm_pass_shape *shape) {
    owned_pass(base);
    texture_add(base, o, shape, NULL, NULL);
}
void rediwm_scene_pass_add_wallpaper_fog(struct wlr_render_pass *base,
        const struct wlr_render_texture_options *o, const struct rediwm_wallpaper_fog *fog) {
    owned_pass(base);
    texture_add(base, o, NULL, fog, NULL);
}
void rediwm_scene_pass_add_texture_contrast(struct wlr_render_pass *base,
        const struct wlr_render_texture_options *o, const struct rediwm_pass_shape *shape,
        const struct rediwm_pass_contrast *contrast) {
    owned_pass(base);
    texture_add(base, o, shape, NULL, contrast);
}
void rediwm_scene_pass_add_shadow(struct wlr_render_pass *base,
        const struct rediwm_pass_shape *shape, const struct rediwm_pass_shadow *shadow) {
    struct pass *p = owned_pass(base);
    struct program *g = shaped_for(p->renderer, shape, false, p->linear != NULL);
    if (p->failed || (shadow->clip && !pixman_region32_not_empty(shadow->clip))) return;
    if (!g->id || !shape_usable(shape) || !isfinite(shadow->offset_x) ||
            !isfinite(shadow->offset_y) || !isfinite(shadow->softness) || shadow->softness > 4096 ||
            fabsf(shadow->offset_x) > 65536 || fabsf(shadow->offset_y) > 65536) {
        p->failed = true;
        return;
    }
    // A quarter pixel is a hard edge; zero would divide by it.
    const float softness = shadow->softness < .25f ? .25f : shadow->softness;
    // The quad reaches the softness past the shape, and as far again as the offset.
    const int pad = (int)ceilf(softness) + (int)ceilf(fmaxf(fabsf(shadow->offset_x), fabsf(shadow->offset_y)));
    const struct wlr_box box = {shape->box.x - pad, shape->box.y - pad,
        shape->box.width + 2 * pad, shape->box.height + 2 * pad};
    scene_pass_setup(p, g, box, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    uniform_4f(g, g->loc.color, shadow->color[0], shadow->color[1], shadow->color[2], shadow->color[3]);
    struct rediwm_pass_shape bare = *shape; // the shadow has no border of its own
    bare.border = 0;
    scene_pass_set_shape(p, g, &bare);
    uniform_1f(g, g->loc.mode, 2.f);
    uniform_2f(g, g->loc.offset, shadow->offset_x, shadow->offset_y);
    uniform_1f(g, g->loc.softness, softness);
    uniform_1f(g, g->loc.hide, shadow->hide_inside ? 1.f : 0.f);
    scene_pass_draw(p, shadow->clip);
}

void rediwm_scene_pass_set_dim(struct wlr_render_pass *base, float brightness, float saturation) {
    struct pass *p = owned_pass(base);
    if (!(brightness >= 0 && brightness <= 1 && saturation >= 0 && saturation <= 1)) {
        p->failed = true;
        return;
    }
    p->dim_brightness = brightness;
    p->dim_saturation = saturation;
}
