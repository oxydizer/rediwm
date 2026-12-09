// The cover-flow switcher's cards (scene_cover_flow.h): each window composed
// flat into the card texture, then drawn turned, deepest card first. Part of
// scene_output.c.
#include "scene_output_internal.h"

// A vertical line across the card at card coordinate `u` (0 left, 1 right, or
// beyond for the edge's margin), in layout space: where it is, the top of the
// card there and the card's height. The card is a perspective view, so equal
// steps of `u` shrink toward the farther side.
struct side { double x, top, height; };
static bool card_side(const struct rediwm_card *c, double u, struct side *out) {
    const double lh = c->left_bottom - c->left_top, rh = c->right_bottom - c->right_top;
    const double den = rh + (lh - rh) * u;
    if (den <= 0) return false;
    const double t = u * lh / den;
    out->x = c->left + (c->right - c->left) * t;
    out->top = c->left_top + (c->right_top - c->left_top) * t;
    out->height = lh + (rh - lh) * t;
    return out->height > 0;
}

static bool render_card(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage, unsigned index) {
    const struct rediwm_cover_flow *flow = &out->cover_flow;
    const struct rediwm_card *c = &flow->cards[index];
    const double lh = c->left_bottom - c->left_top, rh = c->right_bottom - c->right_top;
    const double width_px = (c->right - c->left) * v->scale;
    const double shortest = fmin(lh, rh) * v->scale;
    if (!(lh > 0) || !(rh > 0) || width_px < 1 || shortest < 1) return true;
    // The quad reaches 1.5 device pixels past the card on every side, so the
    // shader can blend each edge pixel by how much of it the card covers. Across,
    // a unit of `u` is narrowest at the shorter side. The margin stays short of
    // the vanishing point.
    double pad_u = 1.5 * fmax(lh, rh) / (width_px * fmin(lh, rh));
    if (lh != rh) pad_u = fmin(pad_u, .5 * fmin(lh, rh) / fabs(lh - rh));
    pad_u = fmin(pad_u, .5);
    const double pad_v = fmin(.5, 1.5 / shortest);
    const bool mirrored = flow->reflection > 0 && flow->reflection_depth > 0;
    const double u0 = -pad_u, u1 = 1 + pad_u, v0 = -pad_v;
    const double v1 = (mirrored ? 1 + flow->reflection_gap + flow->reflection_depth : 1) + pad_v;
    struct side a, b;
    if (!card_side(c, u0, &a) || !card_side(c, u1, &b)) return true;

    const int w = (int)fmax(1, round(c->capture.width * v->scale));
    const int h = (int)fmax(1, round(c->capture.height * v->scale));
    if (!rediwm_scene_pass_begin_card(pass, w, h)) return false;
    struct output_view source = {.area = c->capture, .scale = v->scale};
    source.width = source.trans_width = w;
    source.height = source.trans_height = h;
    source.clip = (struct wlr_box){0, 0, w, h};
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

    struct rediwm_pass_card card = {
        .weights = {1, (float)(a.height / b.height)},
        .uv_rect = {(float)u0, (float)v0, (float)u1, (float)v1},
        .vanish = c->vanish,
        .radius = {(float)(c->radius / c->capture.width), (float)(c->radius / c->capture.height)},
        .reflection = {mirrored ? flow->reflection : 0, flow->reflection_gap, flow->reflection_depth},
        .opacity = c->opacity,
        .accent = {flow->accent[0], flow->accent[1], flow->accent[2], flow->accent[3] * c->accent},
    };
    scene_output_point(v, a.x, a.top + v0 * a.height, card.corners[0]);
    scene_output_point(v, b.x, b.top + v0 * b.height, card.corners[1]);
    scene_output_point(v, a.x, a.top + v1 * a.height, card.corners[2]);
    scene_output_point(v, b.x, b.top + v1 * b.height, card.corners[3]);
    rediwm_scene_pass_end_card(pass, &card, damage);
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
