// Translate the shared visible source and target geometry once for both
// graphics APIs. The vertex order matches the scene triangle strip.
#pragma once
#include "server.h"
#include "../scene_quad.h"
#include "../surface_transform.h"

static inline bool texture_mapping(const struct scene_draw *draw, bool inverted, float uv[8], float dst[4]) {
  const struct scene_view *view = draw->view;
  const struct surface_layout *layout = &draw->source;
  const struct rediwm_content *content = &view->item.content;
  const struct rediwm_source_box source = content->src_box;
  const enum wl_output_transform inverse = surface_inverse(content->transform);
  const int width = pixman_image_get_width(view->buffer->image);
  const int height = pixman_image_get_height(view->buffer->image);
  for (int i = 0; i < 4; i++) {
    double x = (layout->x + positions[2 * i] * layout->width) / view->item.width;
    double y = (layout->y + positions[2 * i + 1] * layout->height) / view->item.height;
    double u, v;
    if (!surface_source_uv(inverse, x, y, &u, &v)) return false;
    uv[2 * i] = (source.x + source.width * u) / width;
    double sample_y = (source.y + source.height * v) / height;
    uv[2 * i + 1] = inverted ? 1 - sample_y : sample_y;
  }
  dst[0] = draw->target.x;
  dst[1] = draw->target.y;
  dst[2] = draw->target.width;
  dst[3] = draw->target.height;
  return true;
}
