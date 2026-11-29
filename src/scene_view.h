// How a layout-space region maps onto one output's buffer. Shared by the owned
// output pass and by damage that has no view node to carry it.
#pragma once
#include <math.h>
#include <stdbool.h>
#include <pixman.h>
#include <wayland-server-protocol.h>
#include <wlr/util/box.h>
#include <wlr/util/region.h>
#include <wlr/util/transform.h>

// Scale from the view's own layout origin, then add its origin in the
// transformed panel, then turn into buffer coordinates. Each view can have a
// different scale. `clip` confines all drawing and damage to its panel pixels.
struct output_view {
    int width, height, trans_width, trans_height;
    int device_x, device_y;
    int tail_x, tail_y;
    float scale;
    enum wl_output_transform transform;
    struct wlr_box area, clip;
};
static inline int output_view_edge(float scaled, int logical, int end, int tail) {
    return (int)roundf(scaled) + (logical >= end ? tail : 0);
}

static inline void output_view_region(pixman_region32_t *region, const struct output_view *v, bool expand) {
    pixman_region32_translate(region, -v->area.x, -v->area.y);
    if (v->tail_x || v->tail_y) {
        // A fixed panel edge can leave part of a device pixel grid. Include
        // the remainder when a region reaches that edge, as the quads do.
        pixman_region32_t scaled;
        pixman_region32_init(&scaled);
        int len;
        const pixman_box32_t *boxes = pixman_region32_rectangles(region, &len);
        for (int i = 0; i < len; i++) {
            const pixman_box32_t *b = &boxes[i];
            const int x = (int)floorf(b->x1 * v->scale);
            const int y = (int)floorf(b->y1 * v->scale);
            const int x2 = v->tail_x && b->x2 >= v->area.width ?
                output_view_edge(b->x2 * v->scale, b->x2, v->area.width, v->tail_x) : (int)ceilf(b->x2 * v->scale);
            const int y2 = v->tail_y && b->y2 >= v->area.height ?
                output_view_edge(b->y2 * v->scale, b->y2, v->area.height, v->tail_y) : (int)ceilf(b->y2 * v->scale);
            pixman_region32_union_rect(&scaled, &scaled, x, y, x2 - x, y2 - y);
        }
        pixman_region32_copy(region, &scaled);
        pixman_region32_fini(&scaled);
    } else {
        wlr_region_scale(region, region, v->scale);
    }
    if (expand && floor(v->scale) != v->scale) wlr_region_expand(region, region, 1);
    if (v->device_x || v->device_y) pixman_region32_translate(region, v->device_x, v->device_y);
    wlr_region_transform(region, region, wlr_output_transform_invert(v->transform),
        v->trans_width, v->trans_height);
}
