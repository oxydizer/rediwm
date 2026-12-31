// Owned output assembly, wlroots 0.20 ABI. Geometry is resolved by projection;
// scene nodes below are resource/feedback transports, never world geometry.
#include "scene_output_internal.h"
#include <wlr/backend/headless.h>

// Negative screen for both private and clean CPU submissions. Only the
// headless backend has no physical planes here. Even a hidden cursor can
// acquire a new image asynchronously. Never mutate cursor policy to pass.
bool rediwm_prompt_output_isolated(struct wlr_output *out) {
    return wlr_output_is_headless(out) && !out->non_desktop &&
        !out->hardware_cursor && !out->cursor_front_buffer &&
        out->attach_render_locks == 0 &&
        out->cursors.next == &out->cursors && out->cursors.prev == &out->cursors &&
        out->layers.next == &out->layers && out->layers.prev == &out->layers;
}

// The parts: scene_output_collect.c turns the graph into this frame's entries,
// scene_output_effects.c decides which glass blurs are re-taken and
// scene_output_draw.c draws entries and effects. This file keeps the
// per-output state, direct scanout, the damage audit and the frame build.

struct rediwm_output_renderer *rediwm_output_renderer_create(struct wlr_renderer *renderer, struct wlr_allocator *allocator, struct wl_event_loop *loop) {
    struct rediwm_output_renderer *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->wlr_renderer = renderer;
    r->prompt_allocator = allocator;
    r->pass = rediwm_scene_renderer_create_for_output(renderer, allocator, loop);
    if (!r->pass) { free(r); return NULL; }
    wl_array_init(&r->entries);
    wl_list_init(&r->outputs);
    return r;
}
void rediwm_output_renderer_watch_surfaces(struct rediwm_output_renderer *r, struct rediwm_projection *projection,
                                           struct wlr_compositor *compositor) {
    rediwm_projection_watch(projection, compositor, rediwm_scene_renderer_upload_observer(r->pass));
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
// The effect walk marks every cache still visible, even if one new cache
// could not be allocated. Reclaim old backdrops on that exit as well.
static void finish_effect_caches(struct output_state *os, bool success) {
    struct effect_cache *cache, *next;
    wl_list_for_each_safe(cache, next, &os->caches, link) {
        if (!cache->seen) cache_destroy(os->renderer, cache);
        else if (!success) cache->valid = false;
    }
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
    wl_list_remove(&os->frame_available.link);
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
    wl_list_init(&os->frame_available.link);
    os->destroy.notify = output_destroyed;
    wl_signal_add(&output->events.destroy, &os->destroy);
    wl_list_insert(&r->outputs, &os->link);
    return os;
}
static void frame_available(struct wl_listener *listener, void *data) {
    (void)data;
    struct output_state *os = wl_container_of(listener, os, frame_available);
    wl_list_remove(&listener->link);
    wl_list_init(&listener->link);
    if (os->output->enabled) wlr_output_schedule_frame(os->output);
}

// Leave the output damage intact and wake it on GPU completion. An output
// that disappears while waiting removes its listener in output_state_destroy.
bool rediwm_output_defer_if_busy(struct rediwm_output_renderer *r, struct wlr_output *output) {
    struct wl_signal *available = rediwm_scene_renderer_busy(r->pass);
    if (!available) return false;
    struct output_state *os = output_state_get(r, output);
    if (!os) return false;
    if (wl_list_empty(&os->frame_available.link)) {
        os->frame_available.notify = frame_available;
        wl_signal_add(available, &os->frame_available);
    }
    return true;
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
    free(r);
}
struct wlr_render_pass *rediwm_output_begin_pass(struct rediwm_output_renderer *r,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    return rediwm_scene_pass_begin(r->pass, buffer, options);
}
bool rediwm_scene_output_set_veil(struct rediwm_output_renderer *r, struct rediwm_scene_output *out, float alpha) {
    alpha = alpha < 0 ? 0 : alpha > 1 ? 1 : alpha;
    struct output_state *os = alpha > 0 ? output_state_get(r, out->output) : output_state_find(r, out->output);
    if (!os) return alpha == 0;
    if (os->veil == alpha) return true;
    os->veil = alpha;
    os->veil_changed = true;
    rediwm_scene_output_damage_whole(out);
    return true;
}
bool rediwm_scene_output_set_linear(struct rediwm_output_renderer *r, struct rediwm_scene_output *out, bool on) {
    struct output_state *os = on ? output_state_get(r, out->output) : output_state_find(r, out->output);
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
    rediwm_scene_output_damage_whole(out);
    return true;
}
bool rediwm_scene_output_set_encode(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        const struct rediwm_pass_encode *encode) {
    static const float neutral[9] = {0};
    const bool is_plain = !encode->pq && !encode->tone_map && encode->sdr_white == 0 &&
        memcmp(encode->adjust, neutral, sizeof(neutral)) == 0;
    struct output_state *os = is_plain ? output_state_find(r, out->output) : output_state_get(r, out->output);
    if (!os) return is_plain;
    if (os->encode.pq == encode->pq && os->encode.sdr_white == encode->sdr_white &&
        os->encode.tone_map == encode->tone_map && !memcmp(os->encode.adjust, encode->adjust, sizeof(encode->adjust))) return true;
    if (os->encode.sdr_white != encode->sdr_white || os->encode.pq != encode->pq) {
        os->linear_valid = os->sdr[0].current = os->sdr[1].current = false;
        struct effect_cache *c;
        wl_list_for_each(c, &os->caches, link) c->valid = false;
    }
    os->encode = *encode;
    rediwm_scene_output_damage_whole(out);
    return true;
}
bool rediwm_scene_output_linear(struct rediwm_output_renderer *r, struct rediwm_scene_output *out) {
    struct output_state *os = output_state_find(r, out->output);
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
struct wlr_buffer *rediwm_scene_output_sdr_for_shm(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        bool deep) {
    struct output_state *os = output_state_find(r, out->output);
    if (!os || !os->linear_wanted || !os->linear_valid || !os->linear) return NULL;
    // Match the swapchain used to negotiate shm when the depth agrees.
    // Both packed 10-bit and NVIDIA's three-byte RGB read require a
    // compatible attachment. IPC still gets an 8-bit copy on deep outputs.
    uint32_t fourcc = out->output->render_format;
    if (deep) {
        if (fourcc != DRM_FORMAT_XRGB2101010 && fourcc != DRM_FORMAT_XBGR2101010) return NULL;
    } else if (fourcc != DRM_FORMAT_XRGB8888 && fourcc != DRM_FORMAT_XBGR8888) {
        fourcc = DRM_FORMAT_ARGB8888;
    }
    const int w = os->linear_width, h = os->linear_height;
    struct wlr_buffer *buffer = os->sdr[deep].buffer;
    if (buffer && (buffer->width != w || buffer->height != h || fourcc != os->sdr[deep].format)) {
        wlr_buffer_drop(buffer);
        os->sdr[deep].buffer = buffer = NULL;
    }
    if (buffer && os->sdr[deep].current) return buffer;
    if (!buffer) {
        os->sdr[deep].buffer = buffer = rediwm_scene_allocate_buffer(r->pass, out->output->allocator, fourcc, w, h);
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
struct wlr_buffer *rediwm_scene_output_sdr_copy(struct rediwm_output_renderer *r, struct rediwm_scene_output *out) {
    return rediwm_scene_output_sdr_for_shm(r, out, false);
}
static void sample(struct entry *e, struct rediwm_scene_output *out, bool scanout) {
    if (e->item.kind == REDIWM_ITEM_RECT) return;
    struct rediwm_buffer *b = rediwm_buffer_from_node(e->transport);
    struct rediwm_output_sample_event event = {
        .output = out, .direct_scanout = scanout,
        .release_timeline = scanout ? out->out_timeline : out->in_timeline,
        .release_point = scanout ? out->out_point : out->in_point,
    };
    wl_signal_emit_mutable(&b->events.output_sample, &event);
}
static bool try_scanout(struct entry *e, struct rediwm_scene_output *out,
        struct wlr_output_state *state, const struct output_view *v) {
    if (e->item.clip || e->item.viewport.width || e->item.kind != REDIWM_ITEM_SURFACE || !out->outputs->direct_scanout ||
        (state->committed & (WLR_OUTPUT_STATE_MODE | WLR_OUTPUT_STATE_ENABLED | WLR_OUTPUT_STATE_RENDER_FORMAT)) ||
        !wlr_output_is_direct_scanout_allowed(out->output)) return false;
    struct rediwm_buffer *b = rediwm_buffer_from_node(e->transport);
    const struct rediwm_content *c = &e->item.content;
    // Without a display release point we can only fence composited reads.
    if (b->wait_timeline && !out->out_timeline) return false;
    // Scanout shows the client's buffer as it is: a dimmed window needs the pass.
    if (!b->buffer || c->transform != v->transform || c->opacity != 1 ||
        c->dim_brightness > 0 || c->dim_saturation > 0 || c->contrast_effect) return false;
    const struct wlr_output_image_description *desc = state->committed & WLR_OUTPUT_STATE_IMAGE_DESCRIPTION ?
        state->image_description : out->output->image_description;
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
        v->logical.x, v->logical.y, v->logical.x + v->logical.width,
        v->logical.y + v->logical.height}) != PIXMAN_REGION_IN) return false;
    struct wlr_output_state pending;
    wlr_output_state_init(&pending);
    if (!wlr_output_state_copy(&pending, state)) { wlr_output_state_finish(&pending); return false; }
    struct wlr_buffer *buffer = b->buffer;
    struct wlr_client_buffer *client = wlr_client_buffer_get(buffer);
    if (client && client->source && client->source->n_locks > 0) buffer = client->source;
    wlr_output_state_set_buffer(&pending, buffer);
    pending.buffer_src_box = rediwm_wlr_source_box(c->src_box);
    pending.buffer_dst_box = dst;
    if (b->wait_timeline)
        wlr_output_state_set_wait_timeline(&pending, b->wait_timeline, b->wait_point);
    if (out->out_timeline)
        wlr_output_state_set_signal_timeline(&pending, out->out_timeline, ++out->out_point);
    bool ok = wlr_output_test_state(out->output, &pending) && wlr_output_state_copy(state, &pending);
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
    struct wlr_output *output = out->output;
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

bool rediwm_scene_output_build_state(struct rediwm_output_renderer *r,
        struct rediwm_projection *projection, struct rediwm_scene_output *out, struct wlr_output_state *state,
        const struct rediwm_node *panorama_wallpaper) {
    if ((state->committed & WLR_OUTPUT_STATE_ENABLED) && !state->enabled) return true;
    struct wlr_output *output = out->output;
    // KMS color state is applied later by Output.commitFrameState, for either presenter.
    struct output_view v = {.width = output->width, .height = output->height,
        .scale = state->committed & WLR_OUTPUT_STATE_SCALE ? state->scale : output->scale,
        .transform = state->committed & WLR_OUTPUT_STATE_TRANSFORM ? state->transform : output->transform,
        .logical = {.x = out->x, .y = out->y}};
    if (state->committed & WLR_OUTPUT_STATE_MODE) {
        v.width = state->mode_type == WLR_OUTPUT_STATE_MODE_FIXED ? state->mode->width : state->custom_mode.width;
        v.height = state->mode_type == WLR_OUTPUT_STATE_MODE_FIXED ? state->mode->height : state->custom_mode.height;
    }
    v.trans_width = v.width;
    v.trans_height = v.height;
    wlr_output_transform_coords(v.transform, &v.trans_width, &v.trans_height);
    v.logical.width = v.trans_width / v.scale;
    v.logical.height = v.trans_height / v.scale;
    if (v.scale != output->scale || v.transform != output->transform ||
        v.width != output->width || v.height != output->height)
        rediwm_scene_output_damage_whole(out);
    r->projection = projection;
    pixman_region32_t covered;
    pixman_region32_init(&covered);
    if (!scene_output_collect_frame(r, out, &v, &covered)) {
        pixman_region32_fini(&covered);
        scene_output_clear_entries(r);
        return false;
    }
    struct entry *entries = r->entries.data;
    size_t len = r->entries.size / sizeof(*entries);
    out->fog_visible = false;
    if (out->fog_wallpaper) {
        for (size_t i = 0; i < len; i++) {
            if (entries[i].transport != out->fog_wallpaper) continue;
            out->fog_visible = pixman_region32_not_empty(&entries[i].visible);
            break;
        }
    }
    // Effects decide before the damage is handed on: a re-blur changes the
    // effect's pixels (reported and kept in the ring for the other buffers) and
    // repaints the whole region it reads (this buffer only).
    pixman_region32_t changed;
    pixman_region32_init(&changed);
    struct output_state *os = r->has_backdrops ? output_state_get(r, output) : NULL;
    struct output_state *veiled = output_state_find(r, output);
    const float veil = veiled ? veiled->veil : 0;
    if (r->has_backdrops && (!os || !scene_output_decide_effects(r, os, out, &v, &changed))) {
        if (os) finish_effect_caches(os, false);
        if (veiled) veiled->linear_valid = false;
        rediwm_scene_output_damage_whole(out);
        pixman_region32_fini(&changed);
        pixman_region32_fini(&covered);
        scene_output_clear_entries(r);
        return false;
    }
    if (pixman_region32_not_empty(&changed)) {
        pixman_region32_intersect_rect(&changed, &changed, 0, 0, v.width, v.height);
        wlr_damage_ring_add(&out->damage_ring, &changed);
        pixman_region32_union(&out->pending_commit_damage,
            &out->pending_commit_damage, &changed);
    }
    pixman_region32_fini(&changed);
    if (out->panorama.source.width) {
        const struct wlr_box area = scene_output_panorama_bounds(out->panorama.source, &v);
        // Projection damage is in the panes' source space. Warp the panes
        // again whenever anything in that space changes.
        pixman_box32_t extent = {area.x, area.y, area.x + area.width, area.y + area.height};
        if (pixman_region32_contains_rectangle(&out->pending_commit_damage, &extent) != PIXMAN_REGION_OUT) {
            pixman_region32_t redraw;
            pixman_region32_init_rect(&redraw, area.x, area.y, area.width, area.height);
            wlr_damage_ring_add(&out->damage_ring, &redraw);
            pixman_region32_union(&out->pending_commit_damage, &out->pending_commit_damage, &redraw);
            pixman_region32_fini(&redraw);
        }
    }
    if (out->cover_flow.count) {
        // The cards show windows composed elsewhere in the layout: anything
        // changing over the area they are drawn in redraws them all.
        const struct wlr_box area = scene_output_panorama_bounds(out->cover_flow.source, &v);
        pixman_box32_t extent = {area.x, area.y, area.x + area.width, area.y + area.height};
        if (pixman_region32_contains_rectangle(&out->pending_commit_damage, &extent) != PIXMAN_REGION_OUT) {
            pixman_region32_t redraw;
            pixman_region32_init_rect(&redraw, area.x, area.y, area.width, area.height);
            wlr_damage_ring_add(&out->damage_ring, &redraw);
            pixman_region32_union(&out->pending_commit_damage, &out->pending_commit_damage, &redraw);
            pixman_region32_fini(&redraw);
        }
    }
    wlr_output_state_set_damage(state, &out->pending_commit_damage);
    // A night-light matrix runs in the PQ encode. A matching PQ surface
    // still needs composition while that adjustment is active.
    static const float neutral[9] = {0};
    const bool adjusted = veiled && veiled->encode.pq &&
        memcmp(veiled->encode.adjust, neutral, sizeof(neutral)) != 0;
    bool scanout = !out->panorama.source.width && !out->cover_flow.count && len == 1 && veil == 0 && !adjusted && try_scanout(&entries[0], out, state, &v);
    // Scan-out bypasses the FP16 image, which then misses what changed.
    if (scanout && veiled) veiled->linear_valid = false;
    if (out->prev_scanout != scanout) {
        out->prev_scanout = scanout;
        wlr_log(WLR_DEBUG, "Direct scan-out %s", scanout ? "enabled" : "disabled");
    }
    bool ok = scanout, linear = false;
    struct wlr_buffer *buffer = NULL;
    if (scanout) goto done;
    if (!scene_output_configure_swapchain(out, state)) goto done;
    buffer = wlr_swapchain_acquire(output->swapchain);
    if (!buffer) goto done;
    linear = veiled && veiled->linear_wanted && linear_ready(r, veiled, buffer);
    if (veiled && veiled->encode.pq && !linear) goto done;
    const struct wlr_buffer_pass_options pass_options = {.signal_timeline = out->in_timeline,
        .signal_point = ++out->in_point};
    struct wlr_render_pass *pass = linear ? rediwm_scene_pass_begin_linear(r->pass, buffer, &pass_options, veiled->linear) :
        rediwm_scene_pass_begin(r->pass, buffer, &pass_options);
    if (!pass) goto done;
    rediwm_scene_pass_set_destination(pass, veiled ? &veiled->encode : NULL);
    // `damage` is what this buffer lacks; `draw` what the pass draws: the same,
    // except that a linear pass keeps its FP16 image and draws into it only
    // what changed since the last frame (all of it when the image is not
    // whole), then encodes `damage` from it.
    pixman_region32_t damage, background, draw;
    pixman_region32_init(&damage);
    pixman_region32_init(&background);
    pixman_region32_init(&draw);
    wlr_damage_ring_rotate_buffer(&out->damage_ring, buffer, &damage);
    pixman_region32_intersect_rect(&damage, &damage, 0, 0, v.width, v.height);
    if (linear) update_capture_state(veiled, entries, len);
    if (!linear) pixman_region32_copy(&draw, &damage);
    else if (veiled->linear_valid) {
        pixman_region32_intersect_rect(&draw, &out->pending_commit_damage, 0, 0, v.width, v.height);
    } else pixman_region32_init_rect(&draw, 0, 0, v.width, v.height);
    // D3.5d experiment A (also half of C): draw the whole output every frame
    // from the current scene, with the blur decisions left as they were. The
    // swapchain's own damage history is untouched, so a buffer acquired later
    // still repaints everything it missed; only this frame draws more.
    if (scene_output_experiment() & EXPERIMENT_FULL_REPAINT) {
        pixman_region32_fini(&draw);
        pixman_region32_init_rect(&draw, 0, 0, buffer->width, buffer->height);
    }
    device_region(&covered, &v, false);
    pixman_region32_subtract(&background, &draw, &covered);
    if (floor(v.scale) != v.scale) {
        wlr_region_expand(&background, &background, 1);
        pixman_region32_intersect(&background, &background, &draw);
    }
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, buffer->width, buffer->height}, .color = {0, 0, 0, 1}, .clip = &background});
    const bool wallpaper_ready = scene_output_prepare_panorama_wallpaper(r, out, pass, &v, panorama_wallpaper, linear);
    ok = scene_output_render_frame(r, out, pass, &v, &draw) && wallpaper_ready;
    if (veil > 0) wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, buffer->width, buffer->height}, .color = {0, 0, 0, veil}, .clip = &draw});
    wlr_output_add_software_cursors_to_render_pass(output, pass, &draw);
    if (linear) rediwm_scene_pass_encode(pass, &damage, &veiled->encode);
    bool submitted = wlr_render_pass_submit(pass);
    if (linear) veiled->linear_valid = ok && submitted;
    // Successful reads still need release points when another item failed to
    // import. No sample event is sent for a failed GPU submission.
    if (submitted) for (size_t i = 0; i < len; i++) if (entries[i].sampled) sample(&entries[i], out, false);
#ifdef REDIWM_DAMAGE_AUDIT
    // The audit's whole-frame redraw is not linear: it would differ everywhere.
    if (submitted && ok && !linear) audit_damage(r, out, buffer, entries, len, &v, &damage, veil);
#endif
    ok = ok && submitted;
    pixman_region32_fini(&background);
    pixman_region32_fini(&damage);
    pixman_region32_fini(&draw);
    if (ok) {
        wlr_output_state_set_buffer(state, buffer);
        if (out->out_timeline) {
            wlr_output_state_set_wait_timeline(state, out->in_timeline, out->in_point);
            wlr_output_state_set_signal_timeline(state, out->out_timeline, ++out->out_point);
        }
    }
done:
    if (buffer) wlr_buffer_unlock(buffer);
    if (!ok) {
        if (out->panorama.source.width) r->panorama_wallpaper.leaf = 0;
        rediwm_scene_output_damage_whole(out);
    }
    pixman_region32_fini(&covered);
    if (ok && veiled) veiled->veil_changed = false;
    if (os) finish_effect_caches(os, ok);
    scene_output_clear_entries(r);
    return ok;
}

// Dedicated prompt producer. No scene entries, swapchain acquisition, cursor,
// effects, output commit or fallback. Each timeline belongs to one allocation.
#if defined(__linux__) && defined(__has_include)
#if __has_include(<linux/sync_file.h>) && __has_include(<sys/ioctl.h>)
#include <sys/ioctl.h>
#include <linux/sync_file.h>
#include <xf86drm.h>
#ifdef SYNC_IOC_FILE_INFO
#define REDIWM_PROMPT_SYNC_FILE 1
#endif
#endif
#endif

#ifdef REDIWM_PROMPT_SYNC_FILE
#include <unistd.h>
#include <wlr/backend.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/render/dmabuf.h>

// wlroots 0.20.2 borrows the DRM fd through the final timeline unref.
// The backend fd is the seat device itself. A retained dup shares its
// authority across VT changes, while closing on loss can strand borrowers.
// No public last-unref notification or independently revocable timeline
// owner has been established. Refuse before touching any session device.
static int prompt_timeline_fd(void) {
    return -1;
}

struct prompt_gpu {
    struct wlr_buffer *buffer;
    struct wlr_drm_syncobj_timeline *render, *display;
    struct wlr_output *output;
    void (*release)(struct prompt_gpu *);
    void (*stage)(struct prompt_gpu *, struct wlr_output_state *);
    bool (*bind_display)(struct prompt_gpu *);
    int (*status)(struct prompt_gpu *, bool);
    // C-private tail. No references to a ledger or output after release.
    struct rediwm_output_renderer *owner;
    int render_fd, display_fd;
    bool submitted, staged, bound, fault;
    size_t pixels;
    struct prompt_gpu *next;
};

// Compositor thread only. Retired entries still charge the allocation cap.
// Never infer release from a present, or a present from a release fence.

static int prompt_gpu_status(struct prompt_gpu *gpu, bool display) {
    // While attached, release is only a veto. The primary plane normally
    // materializes point 1 when replaced, superseded or cleared. Never
    // export an absent point. WAIT_AVAILABLE uses a zero timeout in 0.20.2.
    if (display && gpu->display_fd < 0) {
        bool available = false;
        if (gpu->fault || !gpu->staged || !wlr_drm_syncobj_timeline_check(
                gpu->display, 1, DRM_SYNCOBJ_WAIT_FLAGS_WAIT_AVAILABLE, &available)) {
            gpu->fault = true;
            return -1;
        }
        return available ? 1 : 0;
    }
    const int fd = display ? gpu->display_fd : gpu->render_fd;
    struct sync_file_info info = {0};
    // Snapshot the original sync_file, not a later export of a timeline
    // which may have advanced. A negative fence status is not success.
    if (gpu->fault || fd < 0 || ioctl(fd, SYNC_IOC_FILE_INFO, &info) != 0 ||
            !info.num_fences || info.status < 0 || info.status > 1) {
        gpu->fault = true;
        return -1;
    }
    return info.status;
}

static bool prompt_gpu_bind_display(struct prompt_gpu *gpu) {
    if (!gpu->staged || gpu->bound || prompt_gpu_status(gpu, true) != 0) return false;
    gpu->bound = true;
    return true;
}

static bool prompt_gpu_idle(struct prompt_gpu *gpu) {
    if (gpu->buffer && gpu->buffer->n_locks != 0) return false;
    if (gpu->submitted && prompt_gpu_status(gpu, false) != 1) return false;
    if (!gpu->staged) return true;
    // Detached custody only. This permits producer cleanup, never a
    // presentation receipt or a clean replacement for the modal fence.
    if (gpu->display_fd < 0) {
        if (prompt_gpu_status(gpu, true) != 1) return false;
        gpu->display_fd = wlr_drm_syncobj_timeline_export_sync_file(gpu->display, 1);
        if (gpu->display_fd < 0) {
            gpu->fault = true;
            return false;
        }
    }
    return prompt_gpu_status(gpu, true) == 1;
}

static void prompt_gpu_destroy(struct prompt_gpu *gpu) {
    struct rediwm_output_renderer *r = gpu->owner;
    if (gpu->render_fd >= 0) close(gpu->render_fd);
    if (gpu->display_fd >= 0) close(gpu->display_fd);
    if (gpu->buffer) wlr_buffer_drop(gpu->buffer);
    if (gpu->render) wlr_drm_syncobj_timeline_unref(gpu->render);
    if (gpu->display) wlr_drm_syncobj_timeline_unref(gpu->display);
    // The process owns the borrowed timeline descriptor independently.
    r->prompt_pixels -= gpu->pixels;
    r->prompt_count--;
    free(gpu);
}

// One bounded sweep on private allocation or terminal shutdown. Detach
// first so release callbacks cannot extend this pass or reuse its slots.
// Missing points (including a rejected/ambiguous staged commit), device
// errors and failed exports stay quarantined. Exhaustion denies new work.
static void prompt_gpu_reap(struct rediwm_output_renderer *r) {
    r->prompt_sweeping = true;
    struct prompt_gpu *batch = r->prompt_retired;
    r->prompt_retired = NULL;
    while (batch) {
        struct prompt_gpu *gpu = batch;
        batch = gpu->next;
        if (prompt_gpu_idle(gpu)) {
            prompt_gpu_destroy(gpu);
        } else {
            gpu->next = r->prompt_retired;
            r->prompt_retired = gpu;
        }
    }
    r->prompt_sweeping = false;
}

static void prompt_gpu_release(struct prompt_gpu *gpu) {
    struct rediwm_output_renderer *r = gpu->owner;
    gpu->output = NULL;
    if (prompt_gpu_idle(gpu)) {
        prompt_gpu_destroy(gpu);
        return;
    }
    gpu->next = r->prompt_retired;
    r->prompt_retired = gpu;
}

static void prompt_gpu_stage(struct prompt_gpu *gpu, struct wlr_output_state *state) {
    gpu->staged = true;
    wlr_output_state_set_wait_timeline(state, gpu->render, 1);
    wlr_output_state_set_signal_timeline(state, gpu->display, 1);
}

struct prompt_gpu *rediwm_prompt_gpu_black(struct rediwm_output_renderer *r,
        struct wlr_output *output) {
    const int timeline_fd = prompt_timeline_fd();
    if (timeline_fd < 0) return NULL;
    if (r->prompt_closing || r->prompt_sweeping) return NULL;
    prompt_gpu_reap(r);
    if (r->prompt_closing || output->allocator != r->prompt_allocator ||
            !output->enabled || !output->allocator || !output->swapchain ||
            !output->renderer || output->renderer != r->wlr_renderer ||
            !output->renderer->features.timeline || !output->backend->features.timeline)
        return NULL;
    const struct wlr_drm_format *format = &output->swapchain->format;
    if (format->format != DRM_FORMAT_XRGB8888 && format->format != DRM_FORMAT_ARGB8888)
        return NULL;
    if (output->width <= 0 || output->height <= 0) return NULL;
    const uint64_t pixels = (uint64_t)output->width * output->height;
    if (r->prompt_count >= 64 ||
            pixels > 32u * 1024u * 1024u - r->prompt_pixels) return NULL;
    struct prompt_gpu *gpu = calloc(1, sizeof(*gpu));
    if (!gpu) return NULL;
    gpu->owner = r;
    r->prompt_count++;
    r->prompt_pixels += pixels;
    gpu->pixels = pixels;
    gpu->render_fd = gpu->display_fd = -1;
    gpu->bind_display = prompt_gpu_bind_display;
    gpu->status = prompt_gpu_status;
    gpu->output = output;
    gpu->release = prompt_gpu_release;
    gpu->stage = prompt_gpu_stage;
    gpu->render = wlr_drm_syncobj_timeline_create(timeline_fd);
    gpu->display = wlr_drm_syncobj_timeline_create(timeline_fd);
    if (!gpu->render || !gpu->display) goto fail;
    gpu->buffer = wlr_allocator_create_buffer(output->allocator, output->width, output->height, format);
    struct wlr_dmabuf_attributes dma;
    if (!gpu->buffer || !wlr_buffer_get_dmabuf(gpu->buffer, &dma) ||
            dma.format != format->format || dma.width != output->width || dma.height != output->height)
        goto fail;
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r->pass, gpu->buffer,
        &(struct wlr_buffer_pass_options){.signal_timeline = gpu->render, .signal_point = 1});
    if (!pass) goto fail;
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, output->width, output->height}, .color = {0, 0, 0, 1},
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
    gpu->submitted = true;
    const bool ok = wlr_render_pass_submit(pass);
    gpu->render_fd = wlr_drm_syncobj_timeline_export_sync_file(gpu->render, 1);
    if (!ok || gpu->render_fd < 0) goto fail;
    return gpu;
fail:
    prompt_gpu_release(gpu);
    return NULL;
}
#else
// Keep the private ABI, but never substitute an unsynchronized producer.
struct prompt_gpu;
struct prompt_gpu *rediwm_prompt_gpu_black(struct rediwm_output_renderer *r,
        struct wlr_output *output) {
    (void)r;
    (void)output;
    return NULL;
}
#endif

// The owner seals allocation before callbacks can run. A detached ledger
// alone is insufficient: even an active, unqueued producer pins its owner.
bool rediwm_output_prompt_shutdown(struct rediwm_output_renderer *r) {
    r->prompt_closing = true;
    if (r->prompt_sweeping) return false;
#ifdef REDIWM_PROMPT_SYNC_FILE
    prompt_gpu_reap(r);
#endif
    return r->prompt_count == 0 && r->prompt_pixels == 0 && !r->prompt_retired;
}
