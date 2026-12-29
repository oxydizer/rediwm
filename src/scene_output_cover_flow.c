// The cover-flow switcher's cards (scene_cover_flow.h): each window composed
// flat into the card texture, then drawn turned, deepest card first. Part of
// scene_output.c.
#include "scene_output_internal.h"

static bool render_card(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage, unsigned index) {
    const struct rediwm_cover_flow *flow = &out->cover_flow;
    const struct rediwm_card *c = &flow->cards[index];
    const struct card_geometry geometry = {
        .left = c->left, .right = c->right, .left_top = c->left_top, .left_bottom = c->left_bottom,
        .right_top = c->right_top, .right_bottom = c->right_bottom,
        .width = c->capture.width, .height = c->capture.height,
        .vanish = c->vanish, .radius = c->radius, .opacity = c->opacity, .fold = c->fold,
        .strength = c->accent, .reflection = flow->reflection, .reflection_gap = flow->reflection_gap,
        .reflection_depth = flow->reflection_depth,
        .accent = {flow->accent[0], flow->accent[1], flow->accent[2], flow->accent[3]},
    };
    struct card_projection projected;
    if (!project_card(&geometry, v->scale, &projected)) return true;
    const int w = projected.width, h = projected.height;
    if (!rediwm_scene_pass_begin_card(pass, w, h)) return false;
    struct output_view source = {.logical = c->capture, .scale = v->scale};
    source.width = source.trans_width = w;
    source.height = source.trans_height = h;
    pixman_region32_t full;
    pixman_region32_init_rect(&full, 0, 0, w, h);
    struct entry *entries = r->entries.data;
    bool ok = true;
    for (size_t i = r->entries.size / sizeof(*entries); i > 0; i--) {
        struct entry *e = &entries[i - 1];
        if (e->item.pane == REDIWM_PANE_CARD + index &&
                !scene_output_render_entry(r, e, out, pass, &source, &full, false)) ok = false;
    }
    pixman_region32_fini(&full);

    for (unsigned i = 0; i < 4; ++i)
        scene_output_point(v, projected.layout[i][0], projected.layout[i][1], projected.pass.corners[i]);
    rediwm_scene_pass_end_card(pass, &projected.pass, damage);
    return ok;
}

bool scene_output_render_cards(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage) {
    const struct rediwm_cover_flow *flow = &out->cover_flow;
    const unsigned count = flow->count < REDIWM_CARDS_MAX ? flow->count : REDIWM_CARDS_MAX;
    if (!count) return true;
    const struct wlr_box area = scene_output_panorama_bounds(flow->source, v);
    const pixman_box32_t bounds = {area.x, area.y, area.x + area.width, area.y + area.height};
    if (pixman_region32_contains_rectangle(damage, &bounds) == PIXMAN_REGION_OUT) return true;
    // Deepest first, so nearer cards cover the ones behind them; ties keep
    // their order.
    uint8_t order[REDIWM_CARDS_MAX];
    unsigned n = 0;
    for (unsigned i = 0; i < count; i++) {
        const struct rediwm_card *c = &flow->cards[i];
        if (!(c->opacity > 0) || !(c->right > c->left) || c->capture.width <= 0 || c->capture.height <= 0) continue;
        unsigned j = n++;
        while (j > 0 && flow->cards[order[j - 1]].depth < c->depth) {
            order[j] = order[j - 1];
            j--;
        }
        order[j] = (uint8_t)i;
    }
    bool ok = true;
    for (unsigned k = 0; k < n; k++)
        if (!render_card(r, out, pass, v, damage, order[k])) ok = false;
    return ok;
}
