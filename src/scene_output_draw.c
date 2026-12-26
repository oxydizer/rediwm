// Drawing entries through the owned pass (scene_pass.c): clipped shapes, rects,
// textures, shadows and glass. Part of scene_output.c.
#include "scene_output_internal.h"
#include "scene_texture_ref.h"

// Which device corner each logical corner (tl, tr, br, bl) lands on, found by
// moving a one-pixel box in each corner of a small frame through the same
// transform device_box applies, so the two cannot disagree.
static void device_radii(float out[4], const float in[4], enum wl_output_transform transform) {
    enum { W = 3, H = 5 };
    const struct wlr_box corners[4] = {{0, 0, 1, 1}, {W - 1, 0, 1, 1}, {W - 1, H - 1, 1, 1}, {0, H - 1, 1, 1}};
    const int w = (transform & 1) ? H : W, h = (transform & 1) ? W : H;
    for (int i = 0; i < 4; i++) {
        struct wlr_box b;
        wlr_box_transform(&b, &corners[i], wlr_output_transform_invert(transform), W, H);
        out[b.x < w / 2 ? (b.y < h / 2 ? 0 : 3) : (b.y < h / 2 ? 1 : 2)] = in[i];
    }
}
// A polygon's vertices (layout space) in the shape's device box: the snapped layout
// box `f` is stretched over the device box so the corners of the two coincide, then
// taken through the output's transform with the same probing as device_radii (the
// box's own size matters for a flip, which is why this is not a pixel box).
static void device_points(float out[][2], const double in[][2], int n, struct rediwm_snap f,
                          const struct wlr_box *box, enum wl_output_transform transform) {
    enum { W = 3, H = 5 };
    struct wlr_box px[3], at[3] = {{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}};
    for (int i = 0; i < 3; i++) wlr_box_transform(&px[i], &at[i], wlr_output_transform_invert(transform), W, H);
    const int ex[2] = {px[1].x - px[0].x, px[1].y - px[0].y}, ey[2] = {px[2].x - px[0].x, px[2].y - px[0].y};
    const double pre_w = (transform & 1) ? box->height : box->width, pre_h = (transform & 1) ? box->width : box->height;
    const double shift[2] = {(ex[0] < 0 ? pre_w : 0) + (ey[0] < 0 ? pre_h : 0),
                             (ex[1] < 0 ? pre_w : 0) + (ey[1] < 0 ? pre_h : 0)};
    for (int i = 0; i < n; i++) {
        const double lx = (in[i][0] - f.x) * pre_w / f.width, ly = (in[i][1] - f.y) * pre_h / f.height;
        out[i][0] = (float)(ex[0] * lx + ey[0] * ly + shift[0]);
        out[i][1] = (float)(ex[1] * lx + ey[1] * ly + shift[1]);
    }
}
// Circles retain one uniform scale even when the enclosing quad's snapped
// width and height differ by a pixel. Convert their exact layout-space center
// and unit axis through the output transform, then anchor at the device box.
static void device_sector(struct rediwm_pass_sector *out, const struct rediwm_sector *in,
                          const struct wlr_box *box, const struct output_view *v) {
    *out = (struct rediwm_pass_sector){0};
    if (in->radii[1] <= 0) return;
    enum { W = 3, H = 5 };
    struct wlr_box px[3], at[3] = {{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}};
    for (int i = 0; i < 3; i++) wlr_box_transform(&px[i], &at[i], wlr_output_transform_invert(v->transform), W, H);
    const int ex[2] = {px[1].x - px[0].x, px[1].y - px[0].y};
    const int ey[2] = {px[2].x - px[0].x, px[2].y - px[0].y};
    const double x = (in->center[0] - v->logical.x) * v->scale;
    const double y = (in->center[1] - v->logical.y) * v->scale;
    const int origin[2] = {box->x, box->y};
    for (int i = 0; i < 2; i++) {
        const double shift = (ex[i] < 0 ? v->trans_width : 0) + (ey[i] < 0 ? v->trans_height : 0);
        out->center[i] = (float)(ex[i] * x + ey[i] * y + shift - origin[i]);
        out->axis[i] = (float)(ex[i] * in->axis[0] + ey[i] * in->axis[1]);
        out->radii[i] = (float)(in->radii[i] * v->scale);
        out->half_angle[i] = (float)in->half_angle[i];
    }
}
// The pass's shape for a clip: the clip's box snapped in layout space like any
// item's, then taken to device pixels by the same function as the pieces that
// tile it, so the shape and the quads agree on every pixel column. A ring is
// whole device pixels, never thinner than one.
static void shape_for(struct rediwm_pass_shape *s, const struct rediwm_clip *c, const struct output_view *v) {
    const struct rediwm_snap f = rediwm_edges_snap(c->edges);
    s->box = device_box((struct wlr_box){f.x, f.y, f.width, f.height}, v);
    memset(s->liquid, 0, sizeof(s->liquid));
    memset(s->cloth_edge, 0, sizeof(s->cloth_edge));
    float radii[4];
    for (int i = 0; i < 4; i++) radii[i] = (float)(c->radii[i] * v->scale);
    device_radii(s->radii, radii, v->transform);
    s->poly_count = c->poly_count;
    if (c->poly_count) device_points(s->poly, c->poly, c->poly_count, f, &s->box, v->transform);
    device_sector(&s->sector, &c->sector, &s->box, v);
    s->sector_texture_height = (float)(c->sector_texture_height * v->scale);
    s->sector_texture_flip = v->transform >= WL_OUTPUT_TRANSFORM_FLIPPED ? -1.f : 1.f;
    s->sector_texture_transform = v->transform;
    memset(s->sector_texture_rect, 0, sizeof(s->sector_texture_rect));
    s->border = c->border > 0 ? fmaxf(1.f, roundf((float)(c->border * v->scale))) : 0.f;
    for (int i = 0; i < 4; i++) s->border_color[i] = c->border_color[i];
    s->glow_radius = s->glow_depth = 0;
    memset(s->glow_center, 0, sizeof(s->glow_center));
    memset(s->glow_color, 0, sizeof(s->glow_color));
    if (c->glow_radius > 0 && c->glow_color[3] > 0) {
        // The highlight's point goes through the same transform as the box, as a
        // one-pixel box (the loss is under a layout pixel, far inside its radius).
        const struct wlr_box at = device_box((struct wlr_box){(int)floor(c->glow_x), (int)floor(c->glow_y), 1, 1}, v);
        s->glow_center[0] = at.x + at.width * .5f - s->box.x;
        s->glow_center[1] = at.y + at.height * .5f - s->box.y;
        s->glow_radius = (float)(c->glow_radius * v->scale);
        s->glow_depth = (float)(c->glow_depth * v->scale);
        for (int i = 0; i < 4; i++) s->glow_color[i] = c->glow_color[i];
    }
}
// The node's own texture cache. Do not keep an extra buffer lock: shm clients must
// still update in place.
struct wlr_texture *rediwm_output_buffer_texture(struct rediwm_output_renderer *r, struct rediwm_buffer *b) {
    if (!b->buffer || b->texture) return b->texture;
    struct wlr_client_buffer *client = wlr_client_buffer_get(b->buffer);
    if (client) return client->texture;
    struct wlr_texture *texture = wlr_texture_from_buffer(r->wlr_renderer, b->buffer);
    if (!texture) return NULL;
    struct rediwm_upload_observer uploads = rediwm_scene_renderer_upload_observer(r->pass);
    bool uploaded = uploads.uploaded && uploads.uploaded(uploads.data, b->buffer);
    if (b->own_buffer) {
        b->own_buffer = false;
        wlr_buffer_unlock(b->buffer);
    }
    rediwm_buffer_set_texture(b, texture);
    if (uploaded) {
        b->uploaded = malloc(sizeof(*b->uploaded));
        if (b->uploaded) *b->uploaded = (struct scene_texture_ref){texture, 1};
    }
    return texture;
}
// Most entries lie outside a small repaint, and the region arithmetic below
// (scale, expand, transform) is what costs at fractional scale. Reject from the
// device box first. A clip is a subregion of the entry's box rounded outward by
// wlr_region_scale and then expanded by one pixel, so two pixels of margin
// around the rounded box can never reject an entry that would have drawn.
static bool misses_damage(const struct wlr_box *dst, pixman_region32_t *damage) {
    const pixman_box32_t *extents = pixman_region32_extents(damage);
    return dst->x - 2 >= extents->x2 || dst->x + dst->width + 2 <= extents->x1 ||
        dst->y - 2 >= extents->y2 || dst->y + dst->height + 2 <= extents->y1;
}
static void render_effect(struct entry *e, struct wlr_render_pass *pass, const struct output_view *v,
        struct rediwm_output_renderer *r, struct rediwm_scene_output *out, const pixman_region32_t *clip,
        bool backdrop) {
    struct effect_cache *c = e->cache;
    if (!c) return;
    if (e->reblur && !backdrop && !pixman_region32_not_empty((pixman_region32_t *)clip)) {
        // Hidden here (kept only for another effect's blur): re-take it when shown.
        c->valid = false;
        return;
    }
    if (e->reblur && !backdrop) {
        // Replay what lies below the effect, bottom up, over its padded region.
        c->region = device_box(e->padded, v);
        c->sigma = e->sigma * v->scale;
        rediwm_scene_pass_begin_effect_backdrop(pass, c->region, (float)v->scale);
        struct entry *entries = r->entries.data;
        const size_t len = r->entries.size / sizeof(*entries);
        const size_t here = (size_t)(e - entries);
        // Cull within the blur's region as the screen is culled: walking down from
        // the effect, an item that opaque items below the effect hide entirely is
        // not drawn (a fullscreen client under the taskbar hides everything else).
        pixman_region32_t region, hidden;
        pixman_region32_init_rect(&region, c->region.x, c->region.y, c->region.width, c->region.height);
        pixman_region32_init(&hidden);
        bool draw[len];
        for (size_t j = here + 1; j < len; j++) {
            struct entry *below = &entries[j];
            const struct wlr_box b = device_box(below->box, v);
            draw[j] = pixman_region32_contains_rectangle(&region, &(pixman_box32_t){b.x, b.y, b.x + b.width,
                b.y + b.height}) != PIXMAN_REGION_OUT &&
                pixman_region32_contains_rectangle(&hidden, &(pixman_box32_t){b.x, b.y, b.x + b.width,
                b.y + b.height}) != PIXMAN_REGION_IN;
            if (draw[j] && pixman_region32_not_empty(&below->opaque)) {
                pixman_region32_t opaque;
                pixman_region32_init(&opaque);
                pixman_region32_copy(&opaque, &below->opaque);
                device_region(&opaque, v, false);
                pixman_region32_union(&hidden, &hidden, &opaque);
                pixman_region32_fini(&opaque);
            }
        }
        for (size_t j = len; j > here + 1; j--)
            if (draw[j - 1]) scene_output_render_entry(r, &entries[j - 1], out, pass, v, &region, true);
        pixman_region32_fini(&hidden);
        pixman_region32_fini(&region);
        rediwm_scene_pass_end_backdrop(pass, &c->backdrop, c->sigma);
        c->valid = true;
        c->carried = false;
        rediwm_scene_output_reblurs++;
    }
    if (e->glass.sample_only || !c->valid || !c->backdrop || !pixman_region32_not_empty((pixman_region32_t *)clip)) return;
    const struct wlr_box dst = device_box(e->box, v);
    struct rediwm_pass_shape shape = {.box = dst};
    if (e->item.clip) {
        shape_for(&shape, e->item.clip, v);
    } else {
        const float radius = e->glass.radius * e->item.scale * v->scale;
        for (int i = 0; i < 4; i++) shape.radii[i] = radius;
    }
    shape.border = 0;
    struct rediwm_pass_backdrop o = {.backdrop = c->backdrop, .saturation = e->glass.saturation,
        .opacity = e->glass.opacity * e->item.content.opacity, .clip = clip};
    // The surface over the effect: its alpha is made up to the coverage.
    struct entry *entries = r->entries.data;
    const size_t len = r->entries.size / sizeof(*entries);
    for (size_t i = 0; e->front && i < len; i++) {
        struct entry *f = &entries[i];
        if (f->transport != e->front || f->item.kind == REDIWM_ITEM_RECT) continue;
        struct rediwm_buffer *b = rediwm_buffer_from_node(f->transport);
        if (b->is_single_pixel_buffer || b->transform != WL_OUTPUT_TRANSFORM_NORMAL) break;
        o.front = rediwm_output_buffer_texture(r, b);
        // The alpha read also needs a release point if the ordinary
        // surface draw is outside this frame's damage.
        if (o.front && b->wait_timeline) f->sampled = true;
        o.front_source = b;
        o.front_box = device_box(f->box, v);
        o.front_opacity = f->item.content.opacity;
        break;
    }
    // The effect shows what is behind its window: it is dimmed with the window.
    const struct rediwm_content *content = &e->item.content;
    const bool graded = content->dim_brightness > 0 || content->dim_saturation > 0;
    if (graded) rediwm_scene_pass_set_dim(pass, content->dim_brightness, content->dim_saturation);
    rediwm_scene_pass_add_backdrop(pass, &shape, dst, &o);
    if (graded) rediwm_scene_pass_set_dim(pass, 0, 0);
}
// The kept blur an adaptive-contrast item reads: that of the glass effect it
// names by serial, among this frame's entries below it
// (scene_output_contrast_effect). Those have already drawn, so the blur is this
// frame's and this output's, and no pointer to it outlives the frame. NULL
// when the named effect is not below the item on this output now, or holds no
// blur: the item is then drawn as it is.
static const struct rediwm_backdrop *contrast_backdrop(struct rediwm_output_renderer *r, const struct entry *e) {
    const struct entry *entries = r->entries.data;
    const struct entry *source = scene_output_contrast_effect(entries, r->entries.size / sizeof(*entries),
        (size_t)(e - entries));
    return source && source->cache && source->cache->valid ? source->cache->backdrop : NULL;
}
// Scissor the backdrop to the resolved mask, including holes, on this output.
static void clip_effect_region(const struct rediwm_glass_region *region, const struct output_view *v,
                               pixman_region32_t *clip) {
    // The draw quad already clips a single rectangle to these exact edges.
    if (region->count == 1 || !pixman_region32_not_empty(clip)) return;
    pixman_region32_t mask;
    pixman_region32_init(&mask);
    for (int i = 0; i < region->count; i++) {
        const struct rediwm_snap s = rediwm_edges_snap(region->layout[i]);
        struct wlr_box box = device_box((struct wlr_box){s.x, s.y, s.width, s.height}, v);
        pixman_region32_union_rect(&mask, &mask, box.x, box.y, box.width, box.height);
    }
    pixman_region32_intersect(clip, clip, &mask);
    pixman_region32_fini(&mask);
}
// `backdrop`: drawing into an effect's quarter-size image (stage 5f), where an
// item counts with its whole box, not what is visible of it on screen, and
// `damage` is the region the blur reads.
// The layout region whose device pixels can meet `damage`, cut before converting:
// scaling and expanding every rectangle of a complex visible region (the wallpaper
// around the windows) cost 10% of a frame for a small repaint. A layout point p
// lands within [floor((p - x) s) - 1, ceil((p - x) s) + 1]; the margin covers that.
// Transformed outputs convert the whole region, as before.
static void cut_to_damage(pixman_region32_t *layout, const struct output_view *v, pixman_region32_t *damage) {
    if (v->transform != WL_OUTPUT_TRANSFORM_NORMAL || v->scale <= 0) return;
    const pixman_box32_t *d = pixman_region32_extents(damage);
    const double s = v->scale;
    const int x1 = (int)floor((d->x1 - 3) / s) - 1 + v->logical.x;
    const int y1 = (int)floor((d->y1 - 3) / s) - 1 + v->logical.y;
    const int x2 = (int)ceil((d->x2 + 3) / s) + 1 + v->logical.x;
    const int y2 = (int)ceil((d->y2 + 3) / s) + 1 + v->logical.y;
    if (x2 <= x1 || y2 <= y1) return;
    pixman_region32_intersect_rect(layout, layout, x1, y1, (unsigned)(x2 - x1), (unsigned)(y2 - y1));
}
struct cloth_band { int first, end, offset; };

// Convert the fractional remainder of this strip's translation to a ramp
// in shape-local device coordinates, including flipped and rotated outputs.
static void cloth_edge(struct rediwm_pass_shape *shape, const struct rediwm_clip *clip,
        const struct output_view *v, struct rediwm_bend bend, const struct cloth_band *band) {
    const struct rediwm_snap box = rediwm_edges_snap(clip->edges);
    if (box.width <= 0 || box.height <= 0) return;
    const double first = band->first, end = band->end;
    const double points[3][2] = {{0, first}, {0, end}, {1, first}};
    const double transposed[3][2] = {{first, 0}, {end, 0}, {first, 1}};
    float at[3][2];
    device_points(at, bend.vertical ? transposed : points, 3, box, &shape->box, v->transform);
    float *edge = shape->cloth_edge;
    edge[0] = (at[2][0] - at[0][0]) * .5f;
    edge[1] = (at[2][1] - at[0][1]) * .5f;
    const int axis = edge[0] != 0 ? 1 : 0;
    const float length = at[1][axis] - at[0][axis];
    if (!length) return;
    const double from = rediwm_bend_position(bend, first - .5);
    const double to = rediwm_bend_position(bend, end - .5);
    edge[2] = 2 * (to - from) / length;
    edge[3] = 2 * (from - band->offset) - at[0][axis] * edge[2];
}

// Map the strip axes into the same device coordinates for every leaf,
// including the shadow. Rotations and flips only change the two basis vectors.
static void liquid_shape(struct rediwm_pass_shape *shape, const struct rediwm_liquid *flow,
        const struct output_view *v) {
    const struct rediwm_snap f = flow->frame;
    const struct wlr_box box = device_box((struct wlr_box){f.x, f.y, f.width, f.height}, v);
    if (box.width <= 0 || box.height <= 0) return;
    const double points[3][2] = {{f.x, f.y}, {f.x + f.width, f.y}, {f.x, f.y + f.height}};
    float at[3][2];
    device_points(at, points, 3, f, &box, v->transform);
    float (*data)[4] = shape->liquid;
    data[0][0] = box.x - shape->box.x + at[0][0];
    data[0][1] = box.y - shape->box.y + at[0][1];
    data[0][2] = ceilf(liquid_pad(flow) * v->scale);
    for (int i = 0; i < 2; i++) {
        data[1][i] = at[flow->vertical ? 2 : 1][i] - at[0][i];
        data[1][2 + i] = at[flow->vertical ? 1 : 2][i] - at[0][i];
        data[2][i] = flow->upper[i];
        data[2][2 + i] = flow->lower[i];
        data[3][i] = flow->lift[i];
        data[3][2 + i] = flow->bow[i];
    }
}

static bool draw_entry(struct rediwm_output_renderer *r, struct entry *e, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage, bool backdrop,
        const struct cloth_band *band) {
    if (backdrop && (rediwm_pane_is_view(e->item.pane) || rediwm_pane_is_card(e->item.pane))) return true;
    struct wlr_box dst = device_box(e->box, v);
    const struct rediwm_liquid *flow = &e->item.content.liquid;
    const bool liquid = flow->frame.width != 0;
    struct wlr_box extent = dst;
    if (liquid) {
        const struct rediwm_snap bounds = liquid_bounds(rediwm_edges_snap(e->item.edges), flow);
        extent = device_box((struct wlr_box){bounds.x, bounds.y, bounds.width, bounds.height}, v);
    }
    if (misses_damage(&extent, damage)) return true;
    pixman_region32_t clip, blend, core;
    pixman_region32_init(&clip);
    pixman_region32_init(&blend);
    pixman_region32_init(&core);
    bool graded = false;
    bool client_source = false;
    if (backdrop) {
        pixman_region32_union_rect(&clip, &clip, extent.x, extent.y, extent.width, extent.height);
        if (e->item.pane == REDIWM_PANE_DESKTOP && out->panorama.source.width) {
            const struct wlr_box area = device_box(out->panorama.source, v);
            pixman_region32_t mat;
            pixman_region32_init_rect(&mat, area.x, area.y, area.width, area.height);
            pixman_region32_subtract(&clip, &clip, &mat);
            pixman_region32_fini(&mat);
        }
    } else {
        pixman_region32_copy(&clip, &e->visible);
        cut_to_damage(&clip, v, damage);
        device_region(&clip, v, true);
    }
    if (e->item.viewport.width) {
        const struct wlr_box bounds = device_box(scene_output_box(e->item.viewport), v);
        pixman_region32_intersect_rect(&clip, &clip, bounds.x, bounds.y, bounds.width, bounds.height);
    }
    // Apply after device_region: its conservative expansion must not expose
    // concealed pixels. Both ordinary drawing and backdrop capture use this
    // scissor, while dst and the source rectangle retain their full geometry.
    if (e->item.has_reveal) {
        const struct rediwm_snap reveal = rediwm_edges_snap(e->item.reveal);
        if (reveal.width <= 0 || reveal.height <= 0) {
            pixman_region32_clear(&clip);
        } else {
            const struct wlr_box bounds = device_box(
                (struct wlr_box){reveal.x, reveal.y, reveal.width, reveal.height}, v);
            pixman_region32_intersect_rect(&clip, &clip,
                bounds.x, bounds.y, bounds.width, bounds.height);
        }
    }
    pixman_region32_intersect(&clip, &clip, damage);
    bool ok = true;
    if (e->item.kind == REDIWM_ITEM_EFFECT) {
        // A re-blur takes its blur even where the effect itself is hidden.
        if (e->item.blur_region) clip_effect_region(e->item.blur_region, v, &clip);
        render_effect(e, pass, v, r, out, &clip, backdrop);
        goto done;
    }
    if (!pixman_region32_not_empty(&clip)) goto done;
    if (e->wallpaper_blur && out->panorama.progress >= 1) goto wallpaper_blur;
    if (e->item.kind == REDIWM_ITEM_RIBBON) {
        scene_output_render_ribbon(e, pass, v, dst, &clip);
        goto done;
    }
    // A clipped item is drawn in two parts: `core` (its interior, which the model
    // proves fully covered and opaque) as before, without the shape, and the rest
    // (corners, ring, anything translucent) through the shape.
    struct rediwm_pass_shape shape;
    const bool shaped = e->item.clip != NULL || liquid;
    if (e->item.clip) {
        shape_for(&shape, e->item.clip, v);
        if (band) cloth_edge(&shape, e->item.clip, v, e->item.content.bend, band);
        pixman_region32_copy(&core, &e->opaque);
        device_region(&core, v, false);
        // One rectangle, deeper than the corner arcs and the ring. The model's cover
        // is a cross of up to three, which leaves about twelve scissored draws per
        // window for what a rim of a few shaded pixels costs far less than: draws
        // dominated the output build in a drag.
        float depth = fmaxf(fmaxf(shape.radii[0], shape.radii[1]), fmaxf(shape.radii[2], shape.radii[3]));
        if (shape.poly_count || shape.sector.radii[1] > 0) depth = (float)(e->item.clip->inset * v->scale);
        const int inset = (int)ceilf(fmaxf(depth, shape.border + shape.glow_depth)) + REDIWM_CLIP_OPAQUE_MARGIN;
        if (shape.box.width > 2 * inset && shape.box.height > 2 * inset)
            pixman_region32_intersect_rect(&core, &core, shape.box.x + inset, shape.box.y + inset,
                shape.box.width - 2 * inset, shape.box.height - 2 * inset);
        else
            pixman_region32_clear(&core);
        pixman_region32_intersect(&core, &core, &clip);
        pixman_region32_subtract(&clip, &clip, &core);
    }
    const struct rediwm_content *c = &e->item.content;
    if (liquid) {
        if (!e->item.clip) shape = (struct rediwm_pass_shape){.box = dst};
        liquid_shape(&shape, flow, v);
    }
    if (shaped) memcpy(shape.sector_texture_rect, c->sector_rect, sizeof(shape.sector_texture_rect));
    // A window that is not the focus is drawn dimmed, whole: the pass grades each
    // draw (the interior, the rim and the ring alike) until it is reset below.
    graded = c->dim_brightness > 0 || c->dim_saturation > 0;
    if (graded) rediwm_scene_pass_set_dim(pass, c->dim_brightness, c->dim_saturation);
    if (e->item.kind == REDIWM_ITEM_SHADOW) {
        // The offset is taken to device pixels as the difference of two snapped
        // boxes, so an output transform turns it with them.
        const struct rediwm_shadow *sh = e->item.shadow;
        struct rediwm_clip moved = sh->shape;
        moved.edges.x1 += sh->offset_x;
        moved.edges.x2 += sh->offset_x;
        moved.edges.y1 += sh->offset_y;
        moved.edges.y2 += sh->offset_y;
        struct rediwm_pass_shape at;
        shape_for(&shape, &sh->shape, v);
        if (liquid) liquid_shape(&shape, flow, v);
        shape_for(&at, &moved, v);
        struct rediwm_pass_shadow shadow = {
            .offset_x = (float)(at.box.x - shape.box.x), .offset_y = (float)(at.box.y - shape.box.y),
            .softness = (float)(sh->softness * v->scale), .hide_inside = true, .clip = &clip};
        for (int i = 0; i < 4; i++) shadow.color[i] = sh->color[i] * c->opacity;
        rediwm_scene_pass_add_shadow(pass, &shape, &shadow);
    } else if (e->item.kind == REDIWM_ITEM_RECT) {
        struct wlr_render_rect_options rect = {.box = dst,
            .color = {c->color[0], c->color[1], c->color[2], c->color[3]}};
        if (pixman_region32_not_empty(&core)) {
            rect.clip = &core;
            wlr_render_pass_add_rect(pass, &rect);
        }
        rect.clip = &clip;
        if (!shaped) wlr_render_pass_add_rect(pass, &rect);
        else if (pixman_region32_not_empty(&clip)) rediwm_scene_pass_add_rect_shaped(pass, &rect, &shape);
    } else {
        struct rediwm_buffer *b = rediwm_buffer_from_node(e->transport);
        client_source = b->smoke || rediwm_renderer_is_vulkan(out->output->renderer) || c->transfer_function != 0 || c->primaries != 0 || c->color_encoding != 0;
        if (client_source) rediwm_scene_pass_set_source(pass, b);
        if (b->is_single_pixel_buffer) {
            const uint32_t *color = b->single_pixel_buffer_color;
            // Single-pixel colors and the draw call both use premultiplied RGBA.
            const float factor = c->opacity / (float)UINT32_MAX;
            struct wlr_render_rect_options rect = {.box = dst,
                .color = {color[0] * factor, color[1] * factor, color[2] * factor, color[3] * factor}};
            if (pixman_region32_not_empty(&core)) {
                rect.clip = &core;
                wlr_render_pass_add_rect(pass, &rect);
            }
            rect.clip = &clip;
            if (!shaped) wlr_render_pass_add_rect(pass, &rect);
            else if (pixman_region32_not_empty(&clip)) rediwm_scene_pass_add_rect_shaped(pass, &rect, &shape);
        } else {
            struct wlr_texture *texture = rediwm_output_buffer_texture(r, b);
            if (!texture) { ok = false; goto done; }
            struct wlr_render_texture_options t = {
                .texture = texture, .dst_box = dst, .src_box = rediwm_wlr_source_box(c->src_box),
                .transform = wlr_output_transform_compose(wlr_output_transform_invert(c->transform), v->transform),
                .alpha = &c->opacity, .filter_mode = c->filter_mode,
                .wait_timeline = b->wait_timeline, .wait_point = b->wait_point,
            };
            // Never while taking a blur: what an effect reads is never recolored
            // by another effect's blur, so adaptive drawing cannot recurse.
            const struct rediwm_backdrop *blur = c->contrast_effect && !backdrop ? contrast_backdrop(r, e) : NULL;
            if (blur) {
                struct rediwm_pass_contrast contrast = {.backdrop = blur};
                memcpy(contrast.under, c->contrast_under, sizeof(contrast.under));
                // Recolored text has no opaque interior: draw all of it blended.
                pixman_region32_union(&clip, &clip, &core);
                t.clip = &clip;
                t.blend_mode = WLR_RENDER_BLEND_MODE_PREMULTIPLIED;
                if (pixman_region32_not_empty(&clip))
                    rediwm_scene_pass_add_texture_contrast(pass, &t, shaped ? &shape : NULL, &contrast);
                goto drawn;
            }
            if (pixman_region32_not_empty(&core)) {
                t.clip = &core;
                t.blend_mode = WLR_RENDER_BLEND_MODE_NONE;
                wlr_render_pass_add_texture(pass, &t);
            }
            t.clip = &clip;
            if (shaped) {
                t.blend_mode = WLR_RENDER_BLEND_MODE_PREMULTIPLIED;
                if (pixman_region32_not_empty(&clip)) rediwm_scene_pass_add_texture_shaped(pass, &t, &shape);
            } else {
                pixman_region32_copy(&blend, &e->opaque);
                device_region(&blend, v, false);
                pixman_region32_subtract(&blend, &clip, &blend);
                t.blend_mode = pixman_region32_not_empty(&blend) ? WLR_RENDER_BLEND_MODE_PREMULTIPLIED : WLR_RENDER_BLEND_MODE_NONE;
                if (e->transport == out->fog_wallpaper)
                    rediwm_scene_pass_add_wallpaper_fog(pass, &t, &out->wallpaper_fog);
                else
                    wlr_render_pass_add_texture(pass, &t);
            }
        }
drawn:
        e->sampled = true;
    }
wallpaper_blur:
    if (e->wallpaper_blur) {
        rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = dst}, dst,
            &(struct rediwm_pass_backdrop){.backdrop = e->wallpaper_blur,
                .saturation = 1, .opacity = out->panorama.progress, .clip = &clip});
    }
done:
    // What is drawn next (the next item, the software cursor) is not this item's.
    if (graded) rediwm_scene_pass_set_dim(pass, 0, 0);
    if (client_source) rediwm_scene_pass_set_source(pass, NULL);
    pixman_region32_fini(&clip);
    pixman_region32_fini(&blend);
    pixman_region32_fini(&core);
    return ok;
}

// Draw maximal runs of equal displacement. Shift the view instead of the
// texture so the shadow, clip, ring and subsurfaces all bend together.
bool scene_output_render_entry(struct rediwm_output_renderer *r, struct entry *e, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage, bool backdrop) {
    const struct rediwm_bend bend = e->item.content.bend;
    if (!bend.span) return draw_entry(r, e, out, pass, v, damage, backdrop, NULL);
    const bool vertical = bend.vertical;
    const int start = vertical ? e->box.x : e->box.y;
    const int end = start + (vertical ? e->box.width : e->box.height);
    const int low = vertical ? v->logical.x : v->logical.y;
    const int high = low + (vertical ? v->logical.width : v->logical.height);
    const int limit = end < high ? end : high;
    for (int first = start > low ? start : low; first < limit;) {
        int offset = rediwm_bend_offset(bend, first);
        int next = first + 1;
        while (next < limit && rediwm_bend_offset(bend, next) == offset) next++;
        struct wlr_box strip = v->logical;
        if (vertical) { strip.x = first; strip.width = next - first; }
        else { strip.y = first; strip.height = next - first; }
        const struct cloth_band run = {first, next, offset};
        first = next;
        strip = device_box(strip, v);
        if (misses_damage(&strip, damage)) continue;
        pixman_region32_t cut;
        pixman_region32_init_rect(&cut, strip.x, strip.y, strip.width, strip.height);
        pixman_region32_intersect(&cut, &cut, damage);
        const int dx = vertical ? 0 : offset, dy = vertical ? offset : 0;
        struct output_view shifted = *v;
        shifted.logical.x -= dx;
        shifted.logical.y -= dy;
        struct entry band = *e;
        band.item.viewport.x -= dx;
        band.item.viewport.y -= dy;
        pixman_region32_init(&band.visible);
        pixman_region32_copy(&band.visible, &e->visible);
        pixman_region32_translate(&band.visible, -dx, -dy);
        bool ok = draw_entry(r, &band, out, pass, &shifted, &cut, backdrop, &run);
        e->sampled |= band.sampled;
        pixman_region32_fini(&band.visible);
        pixman_region32_fini(&cut);
        if (!ok) return false;
    }
    return true;
}
