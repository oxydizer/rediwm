// Owned output assembly, wlroots 0.20 ABI. Geometry is resolved by projection;
// scene nodes below are resource/feedback transports, never world geometry.
#include "scene_output_internal.h"

// The parts: scene_output_collect.c turns the graph into this frame's entries,
// scene_output_effects.c decides which glass blurs are re-taken and
// scene_output_draw.c draws entries and effects. This file keeps the
// per-output state, direct scanout, the damage audit and the frame build.

struct rediwm_output_renderer *rediwm_output_renderer_create(struct wlr_renderer *renderer, struct wlr_allocator *allocator, struct wl_event_loop *loop) {
    struct rediwm_output_renderer *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->pass = rediwm_scene_renderer_create_for_output(renderer, allocator, loop);
    if (!r->pass) { free(r); return NULL; }
    wl_array_init(&r->entries);
    for (size_t i = 0; i < MAX_VIEWS; i++) wl_array_init(&r->view_entries[i]);
    wl_list_init(&r->outputs);
    return r;
}
bool rediwm_output_renderer_enable_shapes(struct rediwm_output_renderer *r) {
    return rediwm_scene_renderer_enable_shapes(r->pass);
}
bool rediwm_output_renderer_enable_external(struct rediwm_output_renderer *r) {
    return rediwm_scene_renderer_enable_external(r->pass);
}
bool rediwm_output_renderer_enable_polygons(struct rediwm_output_renderer *r) {
    return rediwm_scene_renderer_enable_polygons(r->pass);
}
bool rediwm_output_renderer_enable_backdrops(struct rediwm_output_renderer *r) {
    r->has_backdrops = rediwm_scene_renderer_enable_backdrops(r->pass);
    return r->has_backdrops;
}
bool rediwm_output_renderer_set_ribbons(struct rediwm_output_renderer *r, bool enabled) {
    return rediwm_scene_renderer_set_ribbons(r->pass, enabled);
}
static void cache_destroy(struct rediwm_output_renderer *r, struct effect_cache *c) {
    rediwm_scene_renderer_destroy_backdrop(r->pass, c->backdrop);
    wl_list_remove(&c->link);
    free(c);
}
static void clear_sdr_copies(struct output_state *os) {
    for (size_t i = 0; i < 2; i++) {
        if (os->sdr[i].buffer) wlr_buffer_drop(os->sdr[i].buffer);
        os->sdr[i].buffer = NULL;
        os->sdr[i].current = false;
    }
}
static void output_state_destroy(struct output_state *os) {
    struct effect_cache *c, *next;
    wl_list_for_each_safe(c, next, &os->caches, link) cache_destroy(os->renderer, c);
    rediwm_scene_renderer_destroy_linear_target(os->renderer->pass, os->linear);
    clear_sdr_copies(os);
    wl_list_remove(&os->destroy.link);
    wl_list_remove(&os->link);
    free(os);
}
static void output_destroyed(struct wl_listener *listener, void *data) {
    (void)data;
    struct output_state *os = wl_container_of(listener, os, destroy);
    output_state_destroy(os);
}
static struct output_state *output_state_find(struct rediwm_output_renderer *r, struct wlr_output *output) {
    struct output_state *os;
    wl_list_for_each(os, &r->outputs, link) if (os->output == output) return os;
    return NULL;
}
static struct output_state *output_state_get(struct rediwm_output_renderer *r, struct wlr_output *output) {
    struct output_state *os = output_state_find(r, output);
    if (os) return os;
    os = calloc(1, sizeof(*os));
    if (!os) return NULL;
    os->renderer = r;
    os->output = output;
    wl_list_init(&os->caches);
    os->destroy.notify = output_destroyed;
    wl_signal_add(&output->events.destroy, &os->destroy);
    wl_list_insert(&r->outputs, &os->link);
    return os;
}
void rediwm_output_renderer_release_panorama(struct rediwm_output_renderer *r) {
    rediwm_scene_renderer_release_pane(r->pass);
    rediwm_scene_renderer_destroy_backdrop(r->pass, r->panorama_wallpaper.image);
    r->panorama_wallpaper.image = NULL;
}
void rediwm_output_renderer_release_cover_flow(struct rediwm_output_renderer *r) {
    rediwm_scene_renderer_release_cards(r->pass);
}
void rediwm_output_renderer_destroy(struct rediwm_output_renderer *r) {
    if (!r) return;
    struct output_state *os, *next;
    wl_list_for_each_safe(os, next, &r->outputs, link) output_state_destroy(os);
    rediwm_scene_renderer_destroy_backdrop(r->pass, r->panorama_wallpaper.image);
    rediwm_scene_renderer_destroy(r->pass);
    wl_array_release(&r->entries);
    for (size_t i = 0; i < MAX_VIEWS; i++) wl_array_release(&r->view_entries[i]);
    free(r);
}
struct wlr_render_pass *rediwm_output_begin_pass(struct rediwm_output_renderer *r,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    return rediwm_scene_pass_begin(r->pass, buffer, options);
}
// The veil, linear image, encode and SDR copies belong to the target's buffer
// and live in the output_state of its wlr_output. Glass caches and software
// cursor history are per view, in the output_state of the view's wlr_output.
// Unsplit, the two are the same.
bool rediwm_scene_target_set_veil(struct rediwm_output_renderer *r, struct rediwm_scene_target *target, float alpha) {
    alpha = alpha < 0 ? 0 : alpha > 1 ? 1 : alpha;
    struct output_state *os = alpha > 0 ? output_state_get(r, target->output) : output_state_find(r, target->output);
    if (!os) return alpha == 0;
    if (os->veil == alpha) return true;
    os->veil = alpha;
    os->veil_changed = true;
    rediwm_scene_target_damage_whole(target);
    return true;
}
bool rediwm_scene_target_set_linear(struct rediwm_output_renderer *r, struct rediwm_scene_target *target, bool on) {
    struct output_state *os = on ? output_state_get(r, target->output) : output_state_find(r, target->output);
    if (!os) return !on;
    if (os->linear_wanted == on) return true;
    os->linear_wanted = on;
    os->linear_valid = false;
    // Kept blurs hold the other encoding, and every pixel changes.
    struct effect_cache *c;
    wl_list_for_each(c, &os->caches, link) c->valid = false;
    if (!on) {
        rediwm_scene_renderer_destroy_linear_target(r->pass, os->linear);
        os->linear = NULL;
        clear_sdr_copies(os);
    }
    os->sdr[0].current = os->sdr[1].current = false;
    rediwm_scene_target_damage_whole(target);
    return true;
}
bool rediwm_scene_target_set_encode(struct rediwm_output_renderer *r, struct rediwm_scene_target *target,
        const struct rediwm_pass_encode *encode) {
    static const float neutral[9] = {0};
    const bool is_plain = !encode->pq && !encode->tone_map && encode->sdr_white == 0 &&
        memcmp(encode->adjust, neutral, sizeof(neutral)) == 0;
    struct output_state *os = is_plain ? output_state_find(r, target->output) : output_state_get(r, target->output);
    if (!os) return is_plain;
    if (os->encode.pq == encode->pq && os->encode.sdr_white == encode->sdr_white &&
        os->encode.tone_map == encode->tone_map && !memcmp(os->encode.adjust, encode->adjust, sizeof(encode->adjust))) return true;
    if (os->encode.sdr_white != encode->sdr_white || os->encode.pq != encode->pq) {
        os->linear_valid = os->sdr[0].current = os->sdr[1].current = false;
        struct effect_cache *c;
        wl_list_for_each(c, &os->caches, link) c->valid = false;
    }
    os->encode = *encode;
    rediwm_scene_target_damage_whole(target);
    return true;
}
bool rediwm_scene_target_linear(struct rediwm_output_renderer *r, struct rediwm_scene_target *target) {
    struct output_state *os = output_state_find(r, target->output);
    return os && os->linear_wanted && os->linear_valid;
}
// The FP16 image for this frame's buffer, made or resized as needed; false (and
// the frame built as before) when the renderer cannot.
static bool linear_ready(struct rediwm_output_renderer *r, struct output_state *os, struct wlr_buffer *buffer) {
    bool fresh = false;
    if (!rediwm_scene_renderer_enable_linear(r->pass) ||
            !rediwm_scene_renderer_ensure_linear_target(r->pass, &os->linear, buffer->width, buffer->height, &fresh)) {
        if (!os->linear_failed) wlr_log(WLR_ERROR, "%s: cannot blend in linear light; output stays as it was", os->output->name);
        os->linear_failed = true;
        os->linear_valid = false;
        return false;
    }
    if (fresh) os->linear_valid = false;
    os->linear_width = buffer->width;
    os->linear_height = buffer->height;
    return true;
}
struct wlr_buffer *rediwm_scene_target_sdr_for_shm(struct rediwm_output_renderer *r, struct rediwm_scene_target *target,
        bool deep) {
    struct output_state *os = output_state_find(r, target->output);
    if (!os || !os->linear_wanted || !os->linear_valid || !os->linear) return NULL;
    // GLES guarantees RGBA8 reads, but a packed 10-bit read requires a
    // compatible FBO. Match the swapchain from which wlroots negotiated shm.
    uint32_t fourcc = deep ? target->output->render_format : DRM_FORMAT_ARGB8888;
    if (deep && fourcc != DRM_FORMAT_XRGB2101010 && fourcc != DRM_FORMAT_XBGR2101010) return NULL;
    const int w = os->linear_width, h = os->linear_height;
    struct wlr_buffer *buffer = os->sdr[deep].buffer;
    if (buffer && (buffer->width != w || buffer->height != h || fourcc != os->sdr[deep].format)) {
        wlr_buffer_drop(buffer);
        os->sdr[deep].buffer = buffer = NULL;
    }
    if (buffer && os->sdr[deep].current) return buffer;
    if (!buffer) {
        os->sdr[deep].buffer = buffer = rediwm_scene_allocate_buffer(r->pass, target->output->allocator, fourcc, w, h);
        if (!buffer) return NULL;
        os->sdr[deep].format = fourcc;
        os->sdr[deep].current = false;
    }
    struct wlr_render_pass *pass = rediwm_scene_pass_begin_linear(r->pass, buffer, NULL, os->linear);
    if (!pass) return NULL;
    pixman_region32_t whole;
    pixman_region32_init_rect(&whole, 0, 0, w, h);
    const struct rediwm_pass_encode sdr = {.tone_map = os->encode.pq && os->hdr_content};
    rediwm_scene_pass_encode(pass, &whole, &sdr);
    pixman_region32_fini(&whole);
    if (!wlr_render_pass_submit(pass)) return NULL;
    os->sdr[deep].current = true;
    return buffer;
}
struct wlr_buffer *rediwm_scene_target_sdr_copy(struct rediwm_output_renderer *r, struct rediwm_scene_target *target) {
    return rediwm_scene_target_sdr_for_shm(r, target, false);
}
static void sample(struct entry *e, struct rediwm_scene_output *out, bool scanout) {
    if (e->item.kind == REDIWM_ITEM_RECT) return;
    struct rediwm_buffer *b = rediwm_buffer_from_node(e->transport);
    const struct rediwm_scene_target *target = out->target;
    struct rediwm_output_sample_event event = {
        .output = out, .direct_scanout = scanout,
        .release_timeline = scanout ? target->out_timeline : target->in_timeline,
        .release_point = scanout ? target->out_point : target->in_point,
    };
    wl_signal_emit_mutable(&b->events.output_sample, &event);
}
static bool try_scanout(struct entry *e, struct rediwm_scene_output *out,
        struct wlr_output_state *state, const struct output_view *v) {
    if (e->item.clip || e->item.viewport.width || e->item.kind != REDIWM_ITEM_SURFACE || !out->outputs->direct_scanout ||
        (state->committed & (WLR_OUTPUT_STATE_MODE | WLR_OUTPUT_STATE_ENABLED | WLR_OUTPUT_STATE_RENDER_FORMAT)) ||
        !wlr_output_is_direct_scanout_allowed(out->target->output)) return false;
    struct rediwm_buffer *b = rediwm_buffer_from_node(e->transport);
    const struct rediwm_content *c = &e->item.content;
    // Scanout shows the client's buffer as it is: a dimmed window needs the pass.
    if (!b->buffer || c->transform != v->transform || c->opacity != 1 ||
        c->dim_brightness > 0 || c->dim_saturation > 0) return false;
    const struct wlr_output_image_description *desc = state->committed & WLR_OUTPUT_STATE_IMAGE_DESCRIPTION ?
        state->image_description : out->target->output->image_description;
    if (desc) {
        if (c->transfer_function != desc->transfer_function || c->primaries != desc->primaries) return false;
    } else if (!((c->transfer_function == 0 && c->primaries == 0) ||
        (c->transfer_function == WLR_COLOR_TRANSFER_FUNCTION_GAMMA22 &&
         c->primaries == WLR_COLOR_NAMED_PRIMARIES_SRGB))) return false;
    if (!((c->color_encoding == WLR_COLOR_ENCODING_NONE && c->color_range == WLR_COLOR_RANGE_NONE) ||
        (c->color_encoding == WLR_COLOR_ENCODING_IDENTITY && c->color_range == WLR_COLOR_RANGE_FULL))) return false;
    struct wlr_box dst = device_box(e->box, v);
    // Keep the guaranteed fullscreen case. Partial coverage never bypasses
    // the black/background draw, even if it was the only visible entry.
    if (dst.x != 0 || dst.y != 0 || dst.width != v->width || dst.height != v->height) return false;
    if (pixman_region32_contains_rectangle(&e->opaque, &(pixman_box32_t){
        v->area.x, v->area.y, v->area.x + v->area.width,
        v->area.y + v->area.height}) != PIXMAN_REGION_IN) return false;
    struct wlr_output_state pending;
    wlr_output_state_init(&pending);
    if (!wlr_output_state_copy(&pending, state)) { wlr_output_state_finish(&pending); return false; }
    struct wlr_buffer *buffer = b->buffer;
    struct wlr_client_buffer *client = wlr_client_buffer_get(buffer);
    if (client && client->source && client->source->n_locks > 0) buffer = client->source;
    wlr_output_state_set_buffer(&pending, buffer);
    pending.buffer_src_box = c->src_box;
    pending.buffer_dst_box = dst;
    if (b->wait_timeline)
        wlr_output_state_set_wait_timeline(&pending, b->wait_timeline, b->wait_point);
    if (out->target->out_timeline)
        wlr_output_state_set_signal_timeline(&pending, out->target->out_timeline, ++out->target->out_point);
    bool ok = wlr_output_test_state(out->target->output, &pending) && wlr_output_state_copy(state, &pending);
    wlr_output_state_finish(&pending);
    if (ok) sample(e, out, true);
    return ok;
}
#ifdef REDIWM_DAMAGE_AUDIT
// Debug audit of the damage (`zig build -Ddamage-audit=true`, TESTING.md): after a
// frame is drawn into the swapchain buffer with only the damage it was given, the
// same entries are drawn whole into a private buffer and the two are compared. A
// difference is a region the damage should have covered; it is logged with the
// entries over it. Reads two frames back every time: slow, and off by default.
static struct { struct wlr_output *output; struct wlr_buffer *buffer; } audit_slots[8];
static bool audit_read(struct wlr_renderer *renderer, struct wlr_buffer *buffer, uint8_t *pixels) {
    struct wlr_texture *texture = wlr_texture_from_buffer(renderer, buffer);
    if (!texture) return false;
    bool ok = wlr_texture_read_pixels(texture, &(struct wlr_texture_read_pixels_options){
        .data = pixels, .format = DRM_FORMAT_ARGB8888, .stride = (uint32_t)buffer->width * 4});
    wlr_texture_destroy(texture);
    return ok;
}
static void audit_damage(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_buffer *real, struct entry *entries, size_t len, const struct output_view *v,
        const pixman_region32_t *damage, float veil) {
    struct wlr_output *output = out->target->output;
    int slot = -1;
    for (int i = 0; i < 8; i++) {
        if (audit_slots[i].output == output) { slot = i; break; }
        if (slot < 0 && !audit_slots[i].output) slot = i;
    }
    if (slot < 0) return;
    if (audit_slots[slot].output != output || (audit_slots[slot].buffer &&
            (audit_slots[slot].buffer->width != real->width || audit_slots[slot].buffer->height != real->height))) {
        if (audit_slots[slot].buffer) wlr_buffer_drop(audit_slots[slot].buffer);
        audit_slots[slot].buffer = NULL;
        audit_slots[slot].output = output;
    }
    if (!audit_slots[slot].buffer)
        audit_slots[slot].buffer = wlr_allocator_create_buffer(output->allocator, real->width, real->height,
            &output->swapchain->format);
    struct wlr_buffer *copy = audit_slots[slot].buffer;
    if (!copy) return;
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r->pass, copy, &(struct wlr_buffer_pass_options){0});
    if (!pass) return;
    struct output_state *os = output_state_find(r, output);
    rediwm_scene_pass_set_destination(pass, os ? &os->encode : NULL);
    pixman_region32_t whole;
    pixman_region32_init_rect(&whole, 0, 0, real->width, real->height);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, real->width, real->height}, .color = {0, 0, 0, 1}, .clip = &whole});
    // Blurs are kept as the real pass left them: this audits damage, not glass.
    for (size_t i = 0; i < len; i++) entries[i].reblur = false;
    scene_output_render_frame(r, out, pass, v, &whole);
    if (veil > 0) wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, real->width, real->height}, .color = {0, 0, 0, veil}, .clip = &whole});
    wlr_output_add_software_cursors_to_render_pass(output, pass, &whole);
    bool submitted = wlr_render_pass_submit(pass);
    pixman_region32_fini(&whole);
    if (!submitted) return;
    const size_t bytes = (size_t)real->width * real->height * 4;
    uint8_t *a = malloc(bytes), *b = malloc(bytes);
    if (a && b && audit_read(output->renderer, real, a) && audit_read(output->renderer, copy, b)) {
        // GLES2 at a fractional scale can differ by a level or two with render history.
        const int tolerance = floor(v->scale) != v->scale ? 3 : 1;
        long differing = 0, inside = 0;
        int x1 = real->width, y1 = real->height, x2 = 0, y2 = 0, worst = 0;
        for (int y = 0; y < real->height; y++) {
            for (int x = 0; x < real->width; x++) {
                const size_t o = ((size_t)y * real->width + x) * 4;
                int d = 0;
                for (int c = 0; c < 4; c++) { int e = abs((int)a[o + c] - (int)b[o + c]); if (e > d) d = e; }
                if (d <= tolerance) continue;
                differing++;
                if (pixman_region32_contains_point((pixman_region32_t *)damage, x, y, NULL)) inside++;
                if (d > worst) worst = d;
                if (x < x1) x1 = x;
                if (y < y1) y1 = y;
                if (x + 1 > x2) x2 = x + 1;
                if (y + 1 > y2) y2 = y + 1;
            }
        }
        if (differing) {
            const pixman_box32_t *ex = pixman_region32_extents((pixman_region32_t *)damage);
            wlr_log(WLR_ERROR, "damage audit %s: %ld pixels differ (worst %d, %ld inside the damage) in %d,%d-%d,%d; "
                "damage %d,%d-%d,%d", output->name, differing, worst, inside, x1, y1, x2, y2,
                ex->x1, ex->y1, ex->x2, ex->y2);
            const struct wlr_box mine = {x1, y1, x2 - x1, y2 - y1};
            for (size_t i = 0; i < len; i++) {
                struct wlr_box hit;
                if (!wlr_box_intersection(&hit, &entries[i].box, &mine)) continue;
                wlr_log(WLR_ERROR, "damage audit:   entry %zu id %llu kind %d opacity %.3f box %d,%d %dx%d clip %d", i,
                    (unsigned long long)entries[i].item.id, (int)entries[i].item.kind,
                    entries[i].item.content.opacity, entries[i].box.x, entries[i].box.y, entries[i].box.width,
                    entries[i].box.height, entries[i].item.clip != NULL);
            }
        }
    }
    free(a);
    free(b);
}
#endif
static void update_capture_state(struct output_state *os, const struct entry *entries, size_t len) {
    os->sdr[0].current = os->sdr[1].current = os->hdr_content = false;
    if (!os->encode.pq) return;
    for (size_t i = 0; i < len; i++) {
        const enum wlr_color_transfer_function tf = entries[i].item.content.transfer_function;
        if (tf == WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ || tf == WLR_COLOR_TRANSFER_FUNCTION_EXT_LINEAR) {
            os->hdr_content = true;
            break;
        }
    }
}

// One view's part of a frame: its geometry, the entries collected for it (kept
// while the other views are collected, swapped into `r->entries` to work on
// them), what they cover, and its glass state.
struct view_frame {
    struct rediwm_scene_output *out;
    struct output_view v;
    struct wl_array entries;
    pixman_region32_t covered; // device pixels, within the view
    struct output_state *os;
};
static void swap_entries(struct rediwm_output_renderer *r, struct view_frame *f) {
    struct wl_array held = r->entries;
    r->entries = f->entries;
    f->entries = held;
}
// Draws the software cursors of a proxy at its place in the target's buffer,
// as wlroots draws an output's own, cut to the view so a cursor across an
// inner edge is drawn once.
static void render_view_cursors(struct wlr_render_pass *pass, const struct view_frame *f,
        const pixman_region32_t *draw, bool mixed_scales) {
    struct wlr_output *output = f->out->output;
    const struct output_view *v = &f->v;
    struct wlr_output_cursor *cursor;
    wl_list_for_each(cursor, &output->cursors, link) {
        if (!cursor->enabled || !cursor->visible || output->hardware_cursor == cursor || !cursor->texture) continue;
        // At mixed scales the same layout coordinate can map to a different
        // panel row in a sibling. Draw only the cursor whose hotspot is here.
        if (mixed_scales && (cursor->x < 0 || cursor->y < 0 ||
                cursor->x >= v->area.width * v->scale || cursor->y >= v->area.height * v->scale)) continue;
        struct wlr_box box = {(int)cursor->x - cursor->hotspot_x + f->out->device_x,
            (int)cursor->y - cursor->hotspot_y + f->out->device_y, cursor->width, cursor->height};
        wlr_box_transform(&box, &box, wlr_output_transform_invert(v->transform), v->trans_width, v->trans_height);
        pixman_region32_t clip;
        pixman_region32_init_rect(&clip, box.x, box.y, box.width, box.height);
        pixman_region32_intersect(&clip, &clip, (pixman_region32_t *)draw);
        if (pixman_region32_not_empty(&clip))
            wlr_render_pass_add_texture(pass, &(struct wlr_render_texture_options){
                .texture = cursor->texture, .src_box = cursor->src_box, .dst_box = box,
                .clip = &clip, .transform = v->transform});
        pixman_region32_fini(&clip);
    }
}

bool rediwm_scene_target_build_state(struct rediwm_output_renderer *r,
        struct rediwm_projection *projection, struct rediwm_scene_target *target, struct wlr_output_state *state, const struct rediwm_node *panorama_wallpaper) {
    if ((state->committed & WLR_OUTPUT_STATE_ENABLED) && !state->enabled) return true;
    struct wlr_output *output = target->output;
    // KMS colour state is applied later by Head.commitFrameState, for either presenter.
    int width = output->width, height = output->height;
    const float scale = state->committed & WLR_OUTPUT_STATE_SCALE ? state->scale : output->scale;
    const enum wl_output_transform transform =
        state->committed & WLR_OUTPUT_STATE_TRANSFORM ? state->transform : output->transform;
    if (state->committed & WLR_OUTPUT_STATE_MODE) {
        width = state->mode_type == WLR_OUTPUT_STATE_MODE_FIXED ? state->mode->width : state->custom_mode.width;
        height = state->mode_type == WLR_OUTPUT_STATE_MODE_FIXED ? state->mode->height : state->custom_mode.height;
    }
    if (scale != output->scale || transform != output->transform ||
        width != output->width || height != output->height)
        rediwm_scene_target_damage_whole(target);
    r->projection = projection;
    struct view_frame frames[MAX_VIEWS];
    size_t count = 0;
    bool ok = true;
    // Effects decide before the damage is handed on: a re-blur changes the
    // effect's pixels (reported and kept in the ring for the other buffers) and
    // repaints the whole region it reads (this buffer only).
    pixman_region32_t changed;
    pixman_region32_init(&changed);
    struct rediwm_scene_output *view;
    wl_list_for_each(view, &target->views, target_link) {
        if (count == MAX_VIEWS) break;
        struct view_frame *f = &frames[count++];
        *f = (struct view_frame){.out = view, .entries = r->view_entries[count - 1]};
        rediwm_scene_output_view(view, width, height, scale, transform, &f->v);
        f->entries.size = 0;
        pixman_region32_init(&f->covered);
        swap_entries(r, f);
        if (!scene_output_collect_frame(r, view, &f->v, &f->covered)) ok = false;
        view->fog_visible = false;
        if (view->fog_wallpaper) {
            struct entry *entries = r->entries.data;
            for (size_t i = 0; i < r->entries.size / sizeof(*entries); i++) {
                if (entries[i].transport != view->fog_wallpaper) continue;
                view->fog_visible = pixman_region32_not_empty(&entries[i].visible);
                break;
            }
        }
        f->os = ok && r->has_backdrops ? output_state_get(r, view->output) : NULL;
        pixman_region32_t view_changed;
        pixman_region32_init(&view_changed);
        if (f->os && !scene_output_decide_effects(r, f->os, view, &f->v, &view_changed)) ok = false;
        pixman_region32_intersect_rect(&view_changed, &view_changed, f->v.clip.x, f->v.clip.y,
            f->v.clip.width, f->v.clip.height);
        pixman_region32_union(&changed, &changed, &view_changed);
        pixman_region32_fini(&view_changed);
        swap_entries(r, f);
        if (!ok) break;
    }
    if (!ok) {
        pixman_region32_fini(&changed);
        for (size_t i = 0; i < count; i++) {
            swap_entries(r, &frames[i]);
            scene_output_clear_entries(r);
            swap_entries(r, &frames[i]);
            r->view_entries[i] = frames[i].entries;
            pixman_region32_fini(&frames[i].covered);
        }
        return false;
    }
    if (pixman_region32_not_empty(&changed)) {
        pixman_region32_intersect_rect(&changed, &changed, 0, 0, width, height);
        wlr_damage_ring_add(&target->damage_ring, &changed);
        pixman_region32_union(&target->pending_commit_damage,
            &target->pending_commit_damage, &changed);
    }
    pixman_region32_fini(&changed);
    for (size_t i = 0; i < count; i++) {
        struct view_frame *f = &frames[i];
        const struct wlr_box sources[] = {f->out->panorama.source, f->out->cover_flow.source};
        for (size_t j = 0; j < 2; j++) {
            if (j == 1 && !f->out->cover_flow.count) continue;
            if (!sources[j].width) continue;
            struct wlr_box area = scene_output_panorama_bounds(sources[j], &f->v);
            if (!wlr_box_intersection(&area, &area, &f->v.clip)) continue;
            pixman_box32_t extent = {area.x, area.y, area.x + area.width, area.y + area.height};
            if (pixman_region32_contains_rectangle(&target->pending_commit_damage, &extent) == PIXMAN_REGION_OUT) continue;
            wlr_damage_ring_add_box(&target->damage_ring, &area);
            pixman_region32_union_rect(&target->pending_commit_damage, &target->pending_commit_damage,
                area.x, area.y, area.width, area.height);
        }
    }
    wlr_output_state_set_damage(state, &target->pending_commit_damage);
    struct output_state *veiled = output_state_find(r, output);
    const float veil = veiled ? veiled->veil : 0;
    // A night-light matrix runs in the PQ encode. A matching PQ surface
    // still needs composition while that adjustment is active.
    static const float neutral[9] = {0};
    const bool adjusted = veiled && veiled->encode.pq &&
        memcmp(veiled->encode.adjust, neutral, sizeof(neutral)) != 0;
    // Scan-out needs one view over the whole buffer: a split is composited.
    bool scanout = false;
    if (count == 1 && !frames[0].out->panorama.source.width && !frames[0].out->cover_flow.count && frames[0].v.clip.x == 0 && frames[0].v.clip.y == 0 &&
            frames[0].v.clip.width == width && frames[0].v.clip.height == height &&
            frames[0].entries.size == sizeof(struct entry) && veil == 0 && !adjusted)
        scanout = try_scanout(frames[0].entries.data, frames[0].out, state, &frames[0].v);
    // Scan-out bypasses the FP16 image, which then misses what changed.
    if (scanout && veiled) veiled->linear_valid = false;
    if (target->prev_scanout != scanout) {
        target->prev_scanout = scanout;
        wlr_log(WLR_DEBUG, "Direct scan-out %s", scanout ? "enabled" : "disabled");
    }
    ok = scanout;
    bool linear = false;
    struct wlr_buffer *buffer = NULL;
    if (scanout) goto done;
    if (count == 0 || !scene_output_configure_swapchain(frames[0].out, state)) goto done;
    buffer = wlr_swapchain_acquire(output->swapchain);
    if (!buffer) goto done;
    linear = veiled && veiled->linear_wanted && linear_ready(r, veiled, buffer);
    if (veiled && veiled->encode.pq && !linear) goto done;
    const struct wlr_buffer_pass_options pass_options = {.signal_timeline = target->in_timeline,
        .signal_point = ++target->in_point};
    struct wlr_render_pass *pass = linear ? rediwm_scene_pass_begin_linear(r->pass, buffer, &pass_options, veiled->linear) :
        rediwm_scene_pass_begin(r->pass, buffer, &pass_options);
    if (!pass) goto done;
    rediwm_scene_pass_set_destination(pass, veiled ? &veiled->encode : NULL);
    // `damage` is what this buffer lacks; `draw` what the pass draws: the same,
    // except that a linear pass keeps its FP16 image and draws into it only
    // what changed since the last frame (all of it when the image is not
    // whole), then encodes `damage` from it.
    pixman_region32_t damage, background, draw, covered;
    pixman_region32_init(&damage);
    pixman_region32_init(&background);
    pixman_region32_init(&draw);
    pixman_region32_init(&covered);
    wlr_damage_ring_rotate_buffer(&target->damage_ring, buffer, &damage);
    pixman_region32_intersect_rect(&damage, &damage, 0, 0, width, height);
    if (linear) {
        // What the views show decides how captures encode an HDR signal.
        bool hdr_content = false;
        for (size_t i = 0; i < count; i++) {
            update_capture_state(veiled, frames[i].entries.data, frames[i].entries.size / sizeof(struct entry));
            hdr_content |= veiled->hdr_content;
        }
        veiled->hdr_content = hdr_content;
    }
    if (!linear) pixman_region32_copy(&draw, &damage);
    else if (veiled->linear_valid) {
        pixman_region32_intersect_rect(&draw, &target->pending_commit_damage, 0, 0, width, height);
    } else pixman_region32_init_rect(&draw, 0, 0, width, height);
    // Black wherever no view's opaque cover reaches, gaps between views included.
    bool fractional_view = false, mixed_scales = false;
    for (size_t i = 0; i < count; i++) {
        fractional_view |= floor(frames[i].v.scale) != frames[i].v.scale;
        mixed_scales |= frames[i].v.scale != frames[0].v.scale;
        device_region(&frames[i].covered, &frames[i].v, false);
        pixman_region32_intersect_rect(&frames[i].covered, &frames[i].covered, frames[i].v.clip.x,
            frames[i].v.clip.y, frames[i].v.clip.width, frames[i].v.clip.height);
        pixman_region32_union(&covered, &covered, &frames[i].covered);
    }
    pixman_region32_subtract(&background, &draw, &covered);
    if (fractional_view) {
        wlr_region_expand(&background, &background, 1);
        pixman_region32_intersect(&background, &background, &draw);
    }
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, buffer->width, buffer->height}, .color = {0, 0, 0, 1}, .clip = &background});
    ok = true;
    for (size_t i = 0; i < count; i++) {
        struct view_frame *f = &frames[i];
        pixman_region32_t part;
        pixman_region32_init(&part);
        pixman_region32_intersect_rect(&part, &draw, f->v.clip.x, f->v.clip.y, f->v.clip.width, f->v.clip.height);
        swap_entries(r, f);
        if (!scene_output_prepare_panorama_wallpaper(r, f->out, pass, &f->v, panorama_wallpaper, linear) ||
                !scene_output_render_frame(r, f->out, pass, &f->v, &part)) ok = false;
        swap_entries(r, f);
        pixman_region32_fini(&part);
    }
    if (veil > 0) wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, buffer->width, buffer->height}, .color = {0, 0, 0, veil}, .clip = &draw});
    for (size_t i = 0; i < count; i++) {
        struct view_frame *f = &frames[i];
        if (f->out->output == output) {
            wlr_output_add_software_cursors_to_render_pass(output, pass, &draw);
            continue;
        }
        pixman_region32_t part;
        pixman_region32_init(&part);
        pixman_region32_intersect_rect(&part, &draw, f->v.clip.x, f->v.clip.y, f->v.clip.width, f->v.clip.height);
        render_view_cursors(pass, f, &part, mixed_scales);
        pixman_region32_fini(&part);
    }
    if (linear) rediwm_scene_pass_encode(pass, &damage, &veiled->encode);
    bool submitted = wlr_render_pass_submit(pass);
    if (linear) veiled->linear_valid = ok && submitted;
    // Successful reads still need release points when another item failed to
    // import. No sample event is sent for a failed GPU submission.
    if (submitted) for (size_t i = 0; i < count; i++) {
        struct entry *entries = frames[i].entries.data;
        const size_t len = frames[i].entries.size / sizeof(*entries);
        for (size_t j = 0; j < len; j++) if (entries[j].sampled) sample(&entries[j], frames[i].out, false);
    }
#ifdef REDIWM_DAMAGE_AUDIT
    // The audit's whole-frame redraw is not linear: it would differ everywhere.
    // It redraws one view over the whole buffer, so it audits unsplit outputs.
    if (submitted && ok && !linear && count == 1) {
        swap_entries(r, &frames[0]);
        audit_damage(r, frames[0].out, buffer, r->entries.data, r->entries.size / sizeof(struct entry),
            &frames[0].v, &damage, veil);
        swap_entries(r, &frames[0]);
    }
#endif
    ok = ok && submitted;
    pixman_region32_fini(&background);
    pixman_region32_fini(&damage);
    pixman_region32_fini(&draw);
    pixman_region32_fini(&covered);
    if (ok) {
        wlr_output_state_set_buffer(state, buffer);
        if (target->in_timeline) {
            wlr_output_state_set_wait_timeline(state, target->in_timeline, target->in_point);
            wlr_output_state_set_signal_timeline(state, target->out_timeline, ++target->out_point);
        }
    }
done:
    if (buffer) wlr_buffer_unlock(buffer);
    if (!ok) {
        r->panorama_wallpaper.leaf = 0;
        rediwm_scene_target_damage_whole(target);
    }
    if (ok && veiled) veiled->veil_changed = false;
    for (size_t i = 0; i < count; i++) {
        struct view_frame *f = &frames[i];
        if (f->os) {
            // Outside the pass: drop the blurs of effects this view no longer shows;
            // after a failed frame, trust none of them.
            struct effect_cache *c, *next;
            wl_list_for_each_safe(c, next, &f->os->caches, link) {
                if (!ok) c->valid = false;
                if (!c->seen) cache_destroy(r, c);
            }
        }
        swap_entries(r, f);
        scene_output_clear_entries(r);
        swap_entries(r, f);
        r->view_entries[i] = f->entries;
        pixman_region32_fini(&f->covered);
    }
    return ok;
}
