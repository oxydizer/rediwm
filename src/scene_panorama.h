#pragma once
#include <math.h>
#include <stdbool.h>
#include <wlr/util/box.h>

enum {
    REDIWM_PANE_LEFT = 1, REDIWM_PANE_CENTER, REDIWM_PANE_RIGHT,
    REDIWM_PANE_BACKGROUND, REDIWM_PANE_DESKTOP,
};

// Panes are drawn over one logical area, `source`, as quads with vertical
// edges of different heights centered on its horizontal midline. Each shows
// its own `sample` of the layout: the center the whole area, a side pane a
// narrower box that its workspace is laid out in, so it is not squeezed.
// A pane zoomed out shows more than its sample: `capture` is the part of the
// layout its texture holds, which covers every fraction a fold passes through.
struct rediwm_pane {
    double left, right;
    double left_height, right_height;
    struct wlr_box sample;
    struct wlr_box capture;
};
struct rediwm_panorama {
    struct wlr_box source;
    struct rediwm_pane panes[3];
    float accent[3], progress;
    float border_growth; // Extra stroke width in logical pixels during a fold.
    // Fraction of each pane's sample shown across and down. Zoomed in (below 1) it is
    // anchored at the top right for window controls; zoomed out, centered.
    float sample_span[3];
};

// The part of the layout pane `index` shows: x, y, width, height.
static inline void rediwm_pane_shown(const struct rediwm_panorama *view, unsigned index, double shown[4]) {
    const struct wlr_box *s = &view->panes[index - 1].sample;
    const double span = view->sample_span[index - 1];
    const double ax = span > 1 ? .5 : 1, ay = span > 1 ? .5 : 0;
    shown[0] = s->x + s->width * ax * (1 - span);
    shown[1] = s->y + s->height * ay * (1 - span);
    shown[2] = s->width * span;
    shown[3] = s->height * span;
}

static inline bool rediwm_pane_is_view(unsigned pane) {
    return pane >= REDIWM_PANE_LEFT && pane <= REDIWM_PANE_RIGHT;
}

static inline bool rediwm_pane_unproject(const struct rediwm_panorama *view,
        unsigned index, double *x, double *y) {
    const struct rediwm_pane *p = &view->panes[index - 1];
    if (p->right <= p->left) return false;
    double u = (*x - p->left) / (p->right - p->left);
    double h = p->left_height + (p->right_height - p->left_height) * u;
    if (h <= 0) return false;
    double v = (*y - view->source.y - view->source.height * .5) / h + .5;
    if (u < 0 || u >= 1 || v < 0 || v >= 1) return false;
    double shown[4];
    rediwm_pane_shown(view, index, shown);
    *x = shown[0] + shown[2] * u * p->right_height / h;
    *y = shown[1] + shown[3] * v;
    return true;
}
