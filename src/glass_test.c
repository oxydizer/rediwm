// Glass registry and its geometry in the graph (stage 5 of docs/plans/scene-graph.md).
// The output pass blurs; its pixel gates are in scene_pass_test.c and
// tests/glass_reblur.py. Needs no GPU.
#include <stdbool.h>
#include <stdlib.h>
static bool fail_next_glass_allocation;
static void *glass_test_calloc(size_t count, size_t size)
{
	if (fail_next_glass_allocation) {
		fail_next_glass_allocation = false;
		return NULL;
	}
	return calloc(count, size);
}
#define calloc glass_test_calloc
#include "glass.c"
#undef calloc
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <drm_fourcc.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/util/log.h>
#include <wlr/types/wlr_output_layout.h>
#include "projection.h"
#include "scene_outputs.h"
#include "scene_graph.h"
#include "scene_output_internal.h"
#include <wlr/backend/headless.h>

struct test_buffer {
	struct wlr_buffer base;
};
static void buffer_destroy(struct wlr_buffer *base)
{
	struct test_buffer *buffer = wl_container_of(base, buffer, base);
	free(buffer);
}
static const struct wlr_buffer_impl buffer_impl = {.destroy = buffer_destroy};
static struct test_buffer *buffer_create(int width, int height)
{
	struct test_buffer *buffer = calloc(1, sizeof(*buffer));
	assert(buffer);
	wlr_buffer_init(&buffer->base, &buffer_impl, width, height);
	return buffer;
}
static void registry_checks(void)
{
	struct rediwm_scene *own = rediwm_scene_create(NULL, NULL);
	assert(own);
	struct glass_engine *engine = rediwm_glass_create();
	assert(engine);
	struct rediwm_buffer *target = rediwm_buffer_create(&own->tree, NULL);
	rediwm_buffer_set_dest_size(target, 200, 60);
	struct glass_effect *effect = rediwm_glass_attach(engine, target, &target->node, GLASS_TITLEBAR);
	assert(effect && rediwm_glass_is_effect_node(&effect->node->node));
	assert(!rediwm_glass_is_effect_node(&target->node));
	// Below its target, so the blur reads what lies under the surface.
	assert(effect->node->node.link.next == &target->node.link);
	struct rediwm_glass_info info;
	assert(!rediwm_glass_effect_info(&target->node, &info));
	assert(rediwm_glass_effect_info(&effect->node->node, &info));
	assert(info.target == target && info.sigma == 22 && info.saturation == 1.5f && info.opacity == 1);
	assert(!info.held && !info.sample_only && info.serial);
	rediwm_glass_configure(effect, 10, .5f);
	assert(rediwm_glass_effect_info(&effect->node->node, &info) && info.radius == 10 && info.opacity == .5f);
	// A node address may be reused; the serial is not.
	struct rediwm_buffer *panel = rediwm_buffer_create(&own->tree, NULL);
	struct glass_effect *other = rediwm_glass_attach(engine, panel, &panel->node, GLASS_PANEL);
	struct rediwm_glass_info other_info;
	assert(rediwm_glass_effect_info(&other->node->node, &other_info));
	assert(other_info.serial != info.serial && other_info.sigma == 26 && other_info.saturation == 1.6f);
	// The dragged titlebar holds its own effect.
	rediwm_glass_hold(engine, effect);
	assert(rediwm_glass_effect_info(&effect->node->node, &info) && info.held);
	assert(rediwm_glass_effect_info(&other->node->node, &other_info) && !other_info.held);
	// Removing the target removes its effect, and a held one is released.
	rediwm_node_destroy(&target->node);
	assert(engine->held == NULL);
	assert(engine->effects.next == &other->link && other->link.next == &engine->effects);
	// Allocation failure leaves nothing behind.
	fail_next_glass_allocation = true;
	assert(!rediwm_glass_attach(engine, panel, &panel->node, GLASS_PANEL));
	// A live notification can turn its blur off without removing its card.
	rediwm_glass_hold(engine, other);
	rediwm_glass_detach(other);
	assert(engine->held == NULL && wl_list_empty(&engine->effects));
	assert(wl_list_length(&own->tree.children) == 1);
	other = rediwm_glass_attach(engine, panel, &panel->node, GLASS_SIDEBAR);
	assert(other && rediwm_glass_effect_info(&other->node->node, &info));
	assert(info.serial != other_info.serial);
	assert(info.sigma == 8 && info.saturation == 1.6f);
	rediwm_glass_detach(other);
	other = rediwm_glass_attach(engine, panel, &panel->node, GLASS_CONTRAST_SAMPLE);
	assert(other && rediwm_glass_effect_info(&other->node->node, &info));
	assert(info.sample_only && info.target == panel && info.serial);
	assert(info.sigma > 0 && info.sigma < 1 && info.opacity == 1);

	rediwm_glass_destroy(engine);
	assert(wl_list_length(&own->tree.children) == 1); // the panel; its effect went
	rediwm_scene_destroy(own);
	fputs("PASS: glass registry: info, serials, holds, target lifetime, allocation failure\n", stderr);
}
static bool projection_input(struct rediwm_buffer *buffer, double *x, double *y) {
    (void)buffer;
    // Model a cropped surface's input callback, including a source-local offset.
    if (*x < 10) return false;
    *x += 7; *y += 9;
    return true;
}
struct items { struct rediwm_item effect, target, client; };
static struct rediwm_node *client_node;
static bool find_items(const struct rediwm_item *item, struct rediwm_node *transport, void *data) {
    struct items *found = data;
    if (item->kind == REDIWM_ITEM_EFFECT) found->effect = *item;
    else if (transport == client_node) found->client = *item;
    else if (transport->type == REDIWM_NODE_BUFFER && !rediwm_buffer_from_node(transport)->buffer &&
             item->width == 200) found->target = *item;
    return true;
}
static void projection_checks(struct rediwm_scene_outputs *scene, struct glass_engine *engine) {
    struct rediwm_scene *own = rediwm_scene_create(NULL, NULL);
    struct rediwm_tree *source = rediwm_tree_create(&own->tree);
    struct rediwm_projection *p = rediwm_projection_create(own, source, scene);
    assert(own && source && p);
    struct rediwm_tree *frame = rediwm_tree_create(source);
    rediwm_node_set_position(&frame->node, 101, 51);
    struct test_buffer *image = buffer_create(400, 260);
    struct rediwm_buffer *client = rediwm_buffer_create(frame, &image->base);
    client_node = &client->node;
    wlr_buffer_drop(&image->base);
    rediwm_buffer_set_source_box(client, &(struct wlr_fbox){10, 10, 380, 240});
    rediwm_buffer_set_dest_size(client, 400, 260);
    client->point_accepts_input = projection_input;
    const double levels[] = {1, .85, .70, .55, 1};
    for (size_t j = 0; j < sizeof(levels)/sizeof(levels[0]); j++) {
        double wz = levels[j];
        assert(rediwm_projection_set_tree_zoom(&frame->node, wz));
        for (size_t i = 0; i < sizeof(levels)/sizeof(levels[0]); i++) {
            double z = levels[i];
            rediwm_projection_sync(p, z, -20, -30, 0, 0);
            struct items found = {0};
            rediwm_projection_for_each_item(p, false, find_items, &found);
            const struct rediwm_item *shown = &found.client;
            assert(shown->kind == REDIWM_ITEM_BUFFER);
            const struct rediwm_snap snap = rediwm_edges_snap(shown->edges);
            assert(snap.x == lround(121*z) && snap.y == lround(81*z));
            assert(snap.width == lround(121*z+400*wz*z) - lround(121*z));
            assert(fabs(shown->scale - wz*z) < .0001);
            assert(shown->content.src_box.x == 10 && shown->content.src_box.width == 380);
            assert(frame->node.x == 101 && frame->node.y == 51);
            assert(client->dst_width == 400 && client->dst_height == 260);
            struct rediwm_hit hit;
            assert(rediwm_projection_node_at(p, snap.x + snap.width * .5, snap.y + snap.height * .5, &hit));
            assert(hit.own == &client->node);
            assert(fabs(hit.x - 207) < .0001 && fabs(hit.y - 139) < .0001);
            assert(!rediwm_projection_node_at(p, snap.x + 1, snap.y + 1, &hit));
        }
    }
    // An effect has its target's box at every zoom, and is shown only with it.
    assert(rediwm_projection_set_tree_zoom(&frame->node, .70));
    struct rediwm_buffer *target = rediwm_buffer_create(frame, NULL);
    rediwm_node_set_position(&target->node, 0, 0);
    rediwm_buffer_set_dest_size(target, 200, 60);
    struct glass_effect *effect = rediwm_glass_attach(engine, target, &target->node, GLASS_TITLEBAR);
    assert(effect);
    for (size_t i = 0; i < sizeof(levels)/sizeof(levels[0]); i++) {
        rediwm_projection_sync(p, levels[i], 0, 0, 0, 0);
        struct items found = {0};
        rediwm_projection_for_each_item(p, false, find_items, &found);
        assert(found.effect.kind == REDIWM_ITEM_EFFECT && found.target.width == 200);
        assert(found.effect.edges.x1 == found.target.edges.x1 && found.effect.edges.y2 == found.target.edges.y2);
        assert(found.effect.width == 200 && found.effect.height == 60);
        assert(fabs(found.effect.scale - .70 * levels[i]) < .0001);
    }
    rediwm_node_set_enabled(&target->node, false);
    rediwm_projection_sync(p, .55, 0, 0, 0, 0);
    struct items hidden = {0};
    rediwm_projection_for_each_item(p, false, find_items, &hidden);
    assert(hidden.effect.kind != REDIWM_ITEM_EFFECT);
    // Source destruction tears down the graph's items, including effects.
    rediwm_node_destroy(&frame->node);
    struct items gone = {0};
    rediwm_projection_for_each_item(p, false, find_items, &gone);
    assert(gone.client.width == 0 && gone.effect.kind != REDIWM_ITEM_EFFECT);
    rediwm_projection_destroy(p);
    rediwm_scene_destroy(own);
    fputs("PASS: projection geometry, input, glass geometry and destruction\n", stderr);
}
// A target without pixels cannot contribute damage. Only the glass leaf can
// account for changes to its inherited reveal.
struct reveal_events {
    int count;
    struct rediwm_damage_event event;
};
static void record_reveal_event(const struct rediwm_damage_event *event, void *data) {
    struct reveal_events *events = data;
    events->count++;
    events->event = *event;
}
static void expect_glass_strip(struct rediwm_projection *p, uint64_t *cursor,
        uint64_t leaf, int x, int width) {
    struct reveal_events events = {0};
    assert(rediwm_projection_damage_events(p, cursor, record_reveal_event, &events));
    assert(events.count == 1 && events.event.leaf == leaf);
    assert(events.event.box.x == x && events.event.box.y == 30);
    assert(events.event.box.width == width && events.event.box.height == 60);
}
static void reveal_checks(struct rediwm_scene_outputs *scene, struct glass_engine *engine) {
    struct rediwm_scene *own = rediwm_scene_create(NULL, NULL);
    assert(own);
    struct rediwm_tree *source = rediwm_tree_create(&own->tree);
    assert(source);
    struct rediwm_projection *p = rediwm_projection_create(own, source, scene);
    assert(p);
    struct rediwm_tree *frame = rediwm_tree_create(source);
    assert(frame);
    rediwm_node_set_position(&frame->node, 20, 30);
    struct rediwm_buffer *target = rediwm_buffer_create(frame, NULL);
    assert(target);
    rediwm_buffer_set_dest_size(target, 200, 60);
    struct glass_effect *effect = rediwm_glass_attach(engine, target, &target->node, GLASS_PANEL);
    assert(effect);
    assert(rediwm_projection_set_reveal_clip(&target->node, &(struct wlr_box){0,0,40,60}));
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    struct items found = {0};
    assert(rediwm_projection_for_each_item(p, false, find_items, &found));
    assert(found.effect.kind == REDIWM_ITEM_EFFECT && found.effect.has_reveal);
    assert(found.effect.reveal.x1 == 20 && found.effect.reveal.x2 == 60);
    const uint64_t leaf = found.effect.id;
    uint64_t cursor = rediwm_projection_damage_cursor(p);
    assert(rediwm_projection_set_reveal_clip(&target->node, &(struct wlr_box){0,0,100,60}));
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    expect_glass_strip(p, &cursor, leaf, 60, 60);
    assert(rediwm_projection_set_reveal_clip(&target->node, &(struct wlr_box){0,0,25,60}));
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    expect_glass_strip(p, &cursor, leaf, 45, 75);
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    struct reveal_events unchanged = {0};
    assert(rediwm_projection_damage_events(p, &cursor, record_reveal_event, &unchanged));
    assert(unchanged.count == 0);
    assert(rediwm_projection_set_reveal_clip(&target->node, NULL));
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    expect_glass_strip(p, &cursor, leaf, 45, 175);
    rediwm_node_set_enabled(&target->node, false);
    rediwm_projection_sync(p, 1, 0, 0, 0, 0);
    expect_glass_strip(p, &cursor, leaf, 20, 200);
    rediwm_projection_destroy(p);
    rediwm_scene_destroy(own);
    fputs("PASS: glass-only reveal damage attribution and lifecycle\n", stderr);
}

// Adaptive contrast through the real frame path (projection, collect, effect
// decisions), without a GPU: an item names its glass effect by serial and reads
// no other; whatever can turn its colour damages all of it, wherever it is.
struct contrast_rig {
    struct rediwm_output_renderer r;
    struct output_state os;
    struct rediwm_scene_output *out;
    struct output_view view;
    pixman_region32_t changed;
};
// Collects and decides one frame; contrast_end finishes it as the pass would.
static void contrast_begin(struct contrast_rig *k) {
    pixman_region32_clear(&k->changed);
    pixman_region32_t covered;
    pixman_region32_init(&covered);
    assert(scene_output_collect_frame(&k->r, k->out, &k->view, &covered));
    pixman_region32_fini(&covered);
    assert(scene_output_decide_effects(&k->r, &k->os, k->out, &k->view, &k->changed));
}
static void contrast_end(struct contrast_rig *k) {
    // render_effect takes every blur it decided on; render_frame then drops the
    // caches of effects not seen this frame.
    struct entry *entries = k->r.entries.data;
    for (size_t i = 0; i < k->r.entries.size / sizeof(*entries); i++) {
        struct entry *e = &entries[i];
        if (e->item.kind != REDIWM_ITEM_EFFECT || !e->reblur) continue;
        e->cache->region = device_box(e->padded, &k->view);
        e->cache->sigma = e->sigma * k->view.scale;
        e->cache->valid = true;
    }
    struct effect_cache *c, *next;
    wl_list_for_each_safe(c, next, &k->os.caches, link)
        if (!c->seen) { wl_list_remove(&c->link); free(c); }
    scene_output_clear_entries(&k->r);
    pixman_region32_clear(&k->out->pending_commit_damage);
}
static size_t entry_of(struct contrast_rig *k, struct rediwm_node *node) {
    const struct entry *entries = k->r.entries.data;
    for (size_t i = 0; i < k->r.entries.size / sizeof(*entries); i++) if (entries[i].transport == node) return i;
    assert(!"no entry for the node");
    return 0;
}
// The effect whose blur `node` reads this frame: its serial, or 0 for none.
static uint64_t contrast_source(struct contrast_rig *k, struct rediwm_node *node) {
    const struct entry *entries = k->r.entries.data;
    const struct entry *e = scene_output_contrast_effect(entries, k->r.entries.size / sizeof(*entries), entry_of(k, node));
    return e ? e->glass.serial : 0;
}
static bool covers(const pixman_region32_t *region, int x, int y, int width, int height) {
    return pixman_region32_contains_rectangle((pixman_region32_t *)region,
        &(pixman_box32_t){x, y, x + width, y + height}) == PIXMAN_REGION_IN;
}
static bool touches(const pixman_region32_t *region, int x, int y, int width, int height) {
    return pixman_region32_contains_rectangle((pixman_region32_t *)region,
        &(pixman_box32_t){x, y, x + width, y + height}) != PIXMAN_REGION_OUT;
}
static struct rediwm_buffer *painted(struct rediwm_tree *parent, int x, int y, int width, int height) {
    struct test_buffer *pixels = buffer_create(width, height);
    struct rediwm_buffer *b = rediwm_buffer_create(parent, &pixels->base);
    wlr_buffer_drop(&pixels->base);
    assert(b);
    rediwm_node_set_position(&b->node, x, y);
    rediwm_buffer_set_dest_size(b, width, height);
    return b;
}
static void contrast_checks(struct glass_engine *engine) {
    struct wl_display *display = wl_display_create();
    struct wlr_backend *backend = wlr_headless_backend_create(wl_display_get_event_loop(display));
    struct wlr_output *output = wlr_headless_add_output(backend, 640, 480);
    assert(display && backend && output);
    struct wlr_output_state state;
    wlr_output_state_init(&state);
    wlr_output_state_set_enabled(&state, true);
    assert(wlr_output_commit_state(output, &state));
    wlr_output_state_finish(&state);
    struct wlr_output_layout *layout = wlr_output_layout_create(display);
    struct rediwm_scene_outputs *outputs = rediwm_scene_outputs_create(layout);
    assert(layout && outputs);
    struct contrast_rig k = {.out = rediwm_scene_output_create(outputs, output, NULL),
        .view = {.logical = {0, 0, 640, 480}, .width = 640, .height = 480, .trans_width = 640,
            .trans_height = 480, .scale = 1, .transform = WL_OUTPUT_TRANSFORM_NORMAL}};
    assert(k.out);
    pixman_region32_init(&k.changed);
    wl_list_init(&k.os.caches);
    wl_array_init(&k.r.entries);
    k.r.has_backdrops = true;
    struct rediwm_scene *own = rediwm_scene_create(NULL, NULL);
    struct rediwm_tree *source = rediwm_tree_create(&own->tree);
    k.r.projection = rediwm_projection_create(own, source, outputs);
    assert(own && source && k.r.projection);
    // Bottom to top: a window, a glass panel, the bar (its background, glass, a chip with glass
    // of its own, the clock), and a label far from the bar that names the same glass.
    struct rediwm_buffer *window = painted(source, 0, 0, 640, 480);
    struct rediwm_buffer *panel = painted(source, 300, 100, 120, 60);
    assert(rediwm_glass_attach(engine, panel, &panel->node, GLASS_PANEL));
    const struct wlr_box panel_box = {300, 100, 120, 60};
    struct rediwm_tree *bar = rediwm_tree_create(source);
    rediwm_node_set_position(&bar->node, 0, 400);
    struct rediwm_buffer *background = painted(bar, 0, 0, 640, 80);
    struct glass_effect *glass = rediwm_glass_attach(engine, background, &background->node, GLASS_TASKBAR);
    struct rediwm_buffer *chip = painted(bar, 200, 10, 120, 60);
    struct glass_effect *chip_glass = rediwm_glass_attach(engine, chip, &chip->node, GLASS_PANEL);
    struct rediwm_buffer *clock = painted(bar, 500, 20, 100, 40);
    struct rediwm_buffer *label = painted(source, 100, 100, 80, 30);
    assert(glass && chip_glass && rediwm_glass_serial(glass) != rediwm_glass_serial(chip_glass));
    assert(rediwm_glass_serial(NULL) == 0);
    rediwm_buffer_set_contrast_effect(clock, rediwm_glass_serial(glass));
    rediwm_buffer_set_contrast_effect(label, rediwm_glass_serial(glass));
    const struct wlr_box clock_box = {500, 420, 100, 40}, label_box = {100, 100, 80, 30};
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);

    // First frame: every blur is new; the clock reads the bar's glass, not the
    // chip's glass between them, and both readers are damaged whole.
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == rediwm_glass_serial(glass));
    assert(contrast_source(&k, &label->node) == rediwm_glass_serial(glass));
    assert(contrast_source(&k, &window->node) == 0);
    assert(covers(&k.changed, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    assert(covers(&k.changed, label_box.x, label_box.y, label_box.width, label_box.height));
    contrast_end(&k);
    // Nothing changed: no blur is re-taken and nothing is damaged for contrast.
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(!pixman_region32_not_empty(&k.changed));
    contrast_end(&k);

    // Partial change below the bar, far from the clock: the bar's blur is re-taken
    // and the clock is damaged whole, as is the label outside the glass's box.
    struct rediwm_buffer *patch = painted(source, 10, 390, 30, 30);
    rediwm_node_place_above(&patch->node, &window->node);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(covers(&k.changed, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    assert(covers(&k.changed, label_box.x, label_box.y, label_box.width, label_box.height));
    contrast_end(&k);
    // A change under unrelated glass, far from the bar's, re-takes only that
    // blur: the readers of the bar's glass are not damaged for it.
    struct rediwm_buffer *far = painted(source, 320, 120, 10, 10);
    rediwm_node_place_above(&far->node, &window->node);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(touches(&k.changed, panel_box.x, panel_box.y, panel_box.width, panel_box.height));
    assert(!touches(&k.changed, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    assert(!touches(&k.changed, label_box.x, label_box.y, label_box.width, label_box.height));
    contrast_end(&k);

    // Restacked above the clock, the bar's glass is not read (its blur would be
    // last frame's); back below it, it is again. The chip's glass never is.
    rediwm_node_place_above(&glass->node->node, &clock->node);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == 0);
    contrast_end(&k);
    rediwm_node_place_below(&glass->node->node, &background->node);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == rediwm_glass_serial(glass));
    contrast_end(&k);

    // Material switching: naming no glass restyles the clock, so it is redrawn
    // whole in its own colour; naming it again restores it.
    rediwm_buffer_set_contrast_effect(clock, 0);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    assert(covers(&k.out->pending_commit_damage, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == 0);
    contrast_end(&k);
    rediwm_buffer_set_contrast_effect(clock, rediwm_glass_serial(glass));
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    assert(covers(&k.out->pending_commit_damage, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == rediwm_glass_serial(glass));
    contrast_end(&k);

    // Effect lifecycle: the bar's glass goes with its background. Its readers are
    // damaged whole once (the label, outside the bar, too) and read nothing.
    const uint64_t old = rediwm_glass_serial(glass);
    rediwm_node_destroy(&background->node);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == 0);
    assert(covers(&k.changed, label_box.x, label_box.y, label_box.width, label_box.height));
    assert(covers(&k.changed, clock_box.x, clock_box.y, clock_box.width, clock_box.height));
    contrast_end(&k);
    // A recreated glass has a new serial: the old name matches nothing until
    // the clock is renamed, and then the new blur colours it.
    background = painted(bar, 0, 0, 640, 80);
    rediwm_node_place_below(&background->node, &chip->node);
    glass = rediwm_glass_attach(engine, background, &background->node, GLASS_TASKBAR);
    assert(glass && rediwm_glass_serial(glass) != old);
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == 0);
    contrast_end(&k);
    rediwm_buffer_set_contrast_effect(clock, rediwm_glass_serial(glass));
    rediwm_projection_sync(k.r.projection, 1, 0, 0, 0, 0);
    contrast_begin(&k);
    assert(contrast_source(&k, &clock->node) == rediwm_glass_serial(glass));
    contrast_end(&k);

    wl_array_release(&k.r.entries);
    struct effect_cache *c, *next;
    wl_list_for_each_safe(c, next, &k.os.caches, link) free(c);
    pixman_region32_fini(&k.changed);
    rediwm_projection_destroy(k.r.projection);
    rediwm_scene_destroy(own);
    rediwm_scene_outputs_destroy(outputs);
    wlr_output_layout_destroy(layout);
    wlr_output_destroy(output);
    wlr_backend_destroy(backend);
    wl_display_destroy(display);
    fputs("PASS: contrast names one glass by serial; re-blur, removal and renaming damage its readers whole\n", stderr);
}
int main(void)
{
	wlr_log_init(WLR_ERROR, NULL);
	registry_checks();
	struct wl_display *display = wl_display_create();
	assert(display);
	struct wlr_output_layout *layout = wlr_output_layout_create(display);
	assert(layout);
	struct rediwm_scene_outputs *scene = rediwm_scene_outputs_create(layout);
	assert(scene);
	struct glass_engine *engine = rediwm_glass_create();
	assert(engine);
	projection_checks(scene, engine);
	reveal_checks(scene, engine);
	contrast_checks(engine);
	rediwm_glass_destroy(engine);
	rediwm_scene_outputs_destroy(scene);
	wlr_output_layout_destroy(layout);
	wl_display_destroy(display);
	return 0;
}
