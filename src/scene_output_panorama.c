#include "scene_output_internal.h"

static double output_x(const struct output_view *v, double x) {
    x -= v->logical.x;
    // The truncated logical width can fall short of the last device pixel.
    return x == v->logical.width ? v->trans_width : x * v->scale;
}

struct wlr_box scene_output_panorama_bounds(struct wlr_box source, const struct output_view *v) {
    const int left = round(output_x(v, source.x));
    const int right = round(output_x(v, source.x + source.width));
    const int top = round((source.y - v->logical.y) * v->scale);
    const int bottom = round((source.y + source.height - v->logical.y) * v->scale);
    struct wlr_box bounds = {left, top, right - left, bottom - top};
    wlr_box_transform(&bounds, &bounds, wlr_output_transform_invert(v->transform),
        v->trans_width, v->trans_height);
    return bounds;
}

void scene_output_point(const struct output_view *v, double x, double y, float point[2]) {
    x = output_x(v, x);
    y = (y - v->logical.y) * v->scale;
    // Transform the basis with the same output transform used for every box.
    const struct wlr_box basis[3] = {{0, 0, 0, 0}, {1, 0, 0, 0}, {0, 1, 0, 0}};
    struct wlr_box to[3];
    for (size_t i = 0; i < 3; i++)
        wlr_box_transform(&to[i], &basis[i], wlr_output_transform_invert(v->transform),
            v->trans_width, v->trans_height);
    point[0] = to[0].x + (to[1].x - to[0].x) * x + (to[2].x - to[0].x) * y;
    point[1] = to[0].y + (to[1].y - to[0].y) * x + (to[2].y - to[0].y) * y;
}

static bool render_panes(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage) {
    const struct rediwm_panorama *view = &out->panorama;
    const struct wlr_box area = scene_output_panorama_bounds(view->source, v);
    const pixman_box32_t bounds = {area.x, area.y, area.x + area.width, area.y + area.height};
    if (pixman_region32_contains_rectangle(damage, &bounds) == PIXMAN_REGION_OUT) return true;
    struct entry *entries = r->entries.data;
    const size_t len = r->entries.size / sizeof(*entries);
    const double mid = view->source.y + view->source.height * .5;
    bool ok = true;
    for (unsigned index = REDIWM_PANE_LEFT; index <= REDIWM_PANE_RIGHT; index++) {
        const struct rediwm_pane *p = &view->panes[index - 1];
        if (p->right <= p->left || p->capture.width <= 0 || p->capture.height <= 0) continue;
        float corners[4][2];
        scene_output_point(v, p->left, mid - p->left_height * .5, corners[0]);
        scene_output_point(v, p->right, mid - p->right_height * .5, corners[1]);
        scene_output_point(v, p->left, mid + p->left_height * .5, corners[2]);
        scene_output_point(v, p->right, mid + p->right_height * .5, corners[3]);
        const float weights[2] = {1, p->left_height / p->right_height};
        // Where the shown part lies in the captured texture.
        const struct wlr_box *c = &p->capture;
        double shown[4];
        rediwm_pane_shown(view, index, shown);
        const float sample_rect[4] = {(shown[0] - c->x) / c->width, (shown[1] - c->y) / c->height,
            shown[2] / c->width, shown[3] / c->height};
        struct output_view source = {.logical = *c, .scale = v->scale};
        source.width = source.trans_width = (int)round(source.logical.width * source.scale);
        source.height = source.trans_height = (int)round(source.logical.height * source.scale);
        if (!rediwm_scene_pass_begin_pane(pass, source.width, source.height)) {
            ok = false;
            break;
        }
        pixman_region32_t full;
        pixman_region32_init_rect(&full, 0, 0, source.width, source.height);
        for (size_t i = len; i > 0; i--) {
            struct entry *e = &entries[i - 1];
            if (e->item.pane == index && !scene_output_render_entry(r, e, out, pass, &source, &full, false)) ok = false;
        }
        pixman_region32_fini(&full);
        // Adjacent panes each paint half of the added width at their shared fold.
        const float growth = view->border_growth * v->scale;
        const float border_growth[3] = {index == REDIWM_PANE_LEFT ? growth : growth * .5f,
            index == REDIWM_PANE_RIGHT ? growth : growth * .5f, growth};
        rediwm_scene_pass_end_pane(pass, corners, weights, view->accent, border_growth,
            sample_rect, index != REDIWM_PANE_CENTER, damage);
    }
    return ok;
}

bool scene_output_render_frame(struct rediwm_output_renderer *r, struct rediwm_scene_output *out,
        struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage) {
    struct entry *entries = r->entries.data;
    bool ok = true;
    for (size_t i = r->entries.size / sizeof(*entries); i > 0; i--) {
        struct entry *e = &entries[i - 1];
        if (rediwm_pane_is_view(e->item.pane) || rediwm_pane_is_card(e->item.pane)) continue;
        if (e->item.pane == REDIWM_PANE_BACKGROUND) {
            if (out->panorama.source.width && !render_panes(r, out, pass, v, damage)) ok = false;
        } else if (e->item.pane == REDIWM_PANE_CARDS) {
            // The cover flow's shade, then the cards over it.
            if (!scene_output_render_entry(r, e, out, pass, v, damage, false)) ok = false;
            if (!scene_output_render_cards(r, out, pass, v, damage)) ok = false;
        } else if (!scene_output_render_entry(r, e, out, pass, v, damage, false)) {
            ok = false;
        }
    }
    return ok;
}
