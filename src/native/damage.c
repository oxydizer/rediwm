// Compare the final layout for this dispatch with the frame actually
// rendered. Never keep a client resource or imported texture alive here.
#include <string.h>
#include "server.h"

struct draw_state {
  uint64_t image;
  struct rediwm_content content;
  struct surface_layout source;
  struct rediwm_snap target;
  int width, height;
  struct color_signal color;
  pixman_transform_t matrix;
};

void image_changed(void *data, struct rediwm_buffer *buffer, const pixman_region32_t *damage) {
  struct server *server = data;
  struct scene_view *view = buffer->node.data;
  if (view) view->image_serial = ++server->image_serial;
}

static struct draw_state current(const struct scene_draw *draw) {
  const struct scene_view *view = draw->view;
  struct draw_state state = {
      .image = view->image_serial, .content = view->item.content,
      .source = draw->source, .target = draw->target,
      .width = view->item.width, .height = view->item.height};
  if (view->surface) {
    state.color = view->surface->color;
    state.matrix = view->surface->source_matrix;
  }
  return state;
}

static bool same(const struct draw_state *old, const struct scene_draw *draw) {
  const struct draw_state next = current(draw);
  return old->image && old->image == next.image &&
      !memcmp(&old->target, &next.target, sizeof next.target) &&
      old->width == next.width && old->height == next.height &&
      !memcmp(&old->source, &next.source, sizeof next.source) &&
      old->color.transfer == next.color.transfer && old->color.wide == next.color.wide &&
      !memcmp(&old->matrix, &next.matrix, sizeof next.matrix) &&
      rediwm_content_equal(&old->content, &next.content);
}

static void include(struct rediwm_snap *bounds, struct rediwm_snap box) {
  if (!box.width || !box.height) return;
  if (!bounds->width) {
    *bounds = box;
    return;
  }
  int right = bounds->x + bounds->width, bottom = bounds->y + bounds->height;
  if (box.x < bounds->x) bounds->x = box.x;
  if (box.y < bounds->y) bounds->y = box.y;
  if (box.x + box.width > right) right = box.x + box.width;
  if (box.y + box.height > bottom) bottom = box.y + box.height;
  bounds->width = right - bounds->x;
  bounds->height = bottom - bounds->y;
}

struct rediwm_snap full_frame(const struct server *server) {
  return (struct rediwm_snap){0, 0, pixman_image_get_width(server->output), pixman_image_get_height(server->output)};
}

struct rediwm_snap frame_damage(struct server *server) {
  struct wl_array *history = &server->draw_history;
  const struct scene_draw *draws = server->draws.data;
  const size_t count = server->draws.size / sizeof *draws;
  const size_t previous = history->size / sizeof(struct draw_state);
  size_t bytes = count * sizeof(struct draw_state);
  if (bytes > history->size && !wl_array_add(history, bytes - history->size)) {
    server->full_repaint = true;
    return full_frame(server);
  }
  struct draw_state *old = history->data;
  struct rediwm_snap damage = {0};
  if (server->full_repaint) {
    damage = full_frame(server);
  } else {
    // Leave common upper layers alone when a lower leaf appears or
    // disappears. A change of order repaints both affected footprints.
    size_t before = previous, after = count;
    if (before != after) {
      while (before && after && same(&old[before - 1], &draws[after - 1])) {
        before--;
        after--;
      }
    }
    for (size_t i = 0; i < before || i < after; i++) {
      if (i < before && i < after && same(&old[i], &draws[i])) continue;
      if (i < before) include(&damage, old[i].target);
      if (i < after) include(&damage, draws[i].target);
    }
  }
  // Rendering either succeeds, reconstructs the frame in software, or
  // terminates the session. No subsequent dispatch sees a partial frame.
  for (size_t i = 0; i < count; i++) old[i] = current(&draws[i]);
  history->size = bytes;
  server->full_repaint = false;
  return damage;
}

bool draw_intersects(const struct scene_draw *draw, struct rediwm_snap area) {
  struct rediwm_snap box = draw->target;
  return box.x < area.x + area.width && area.x < box.x + box.width &&
         box.y < area.y + area.height && area.y < box.y + box.height;
}
