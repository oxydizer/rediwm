// Surface-to-node composition, adapted from wlroots 0.20 types/scene/surface.c (MIT).
#pragma once
#include <pixman.h>
#include <stdbool.h>

struct surface_crop {
  int x, y, width, height;
};

struct surface_layout {
  // Source pixels in surface orientation, possibly fractional after viewport scaling.
  double x, y, width, height;
  int dest_width, dest_height;
};

// The tree has already intersected the crop with the surface. An empty crop
// disables clipping. Opaque is a working copy in logical surface coordinates.
// A false result clears the node instead of sampling an empty source.
static inline bool surface_layout_apply(struct surface_layout *layout, struct surface_crop crop,
                                        pixman_region32_t *opaque) {
  int width = layout->dest_width, height = layout->dest_height;
  if (crop.width > 0 && crop.height > 0) {
    layout->dest_width = crop.width < width - crop.x ? crop.width : width - crop.x;
    layout->dest_height = crop.height < height - crop.y ? crop.height : height - crop.y;
    if (layout->dest_width <= 0 || layout->dest_height <= 0) return false;

    layout->x += crop.x * layout->width / width;
    layout->y += crop.y * layout->height / height;
    layout->width *= (double)layout->dest_width / width;
    layout->height *= (double)layout->dest_height / height;
    pixman_region32_translate(opaque, -crop.x, -crop.y);
    pixman_region32_intersect_rect(opaque, opaque, 0, 0, layout->dest_width, layout->dest_height);
  }
  return layout->dest_width > 0 && layout->dest_height > 0;
}
