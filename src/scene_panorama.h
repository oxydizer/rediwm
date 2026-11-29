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
struct rediwm_pane {
    double left, right;
    double left_height, right_height;
    struct wlr_box sample;
};
struct rediwm_panorama {
    struct wlr_box source;
    struct rediwm_pane panes[3];
    float accent[4];
    float border_growth; // Extra stroke width in logical pixels during a fold.
    float sample_span; // Fraction of each sample shown, anchored at top right for window controls.
};

static inline bool rediwm_pane_is_view(unsigned pane) {
    return pane >= REDIWM_PANE_LEFT && pane <= REDIWM_PANE_RIGHT;
}

static inline bool rediwm_pane_unproject(const struct rediwm_panorama *view,
        unsigned index, double *x, double *y) {
    const struct rediwm_pane *p = &view->panes[index - 1];
    const struct wlr_box *s = &p->sample;
    if (p->right <= p->left) return false;
    double u = (*x - p->left) / (p->right - p->left);
    double h = p->left_height + (p->right_height - p->left_height) * u;
    if (h <= 0) return false;
    double v = (*y - view->source.y - view->source.height * .5) / h + .5;
    if (u < 0 || u >= 1 || v < 0 || v >= 1) return false;
    *x = s->x + s->width + s->width * (u * p->right_height / h - 1) * view->sample_span;
    *y = s->y + s->height * v * view->sample_span;
    return true;
}
