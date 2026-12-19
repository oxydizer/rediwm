// Compare the final layout for this dispatch with the frame actually
// rendered. Never keep a client resource or imported texture alive here.
#include <string.h>
#include "server.h"
#ifdef REDIWM_NATIVE_GLES
#include "dmabuf.h"
#endif

struct rediwm_snap damage_local(struct rediwm_snap box, struct rediwm_snap area) {
  int x = area.x - box.x, y = area.y - box.y;
  int right = x + area.width, bottom = y + area.height;
  if (x < 0) x = 0;
  if (y < 0) y = 0;
  if (right > box.width) right = box.width;
  if (bottom > box.height) bottom = box.height;
  if (right <= x || bottom <= y) return (struct rediwm_snap){0};
  return (struct rediwm_snap){x, y, right - x, bottom - y};
}

// Previous pixels and accumulated damage are local to one head. The
// current frame can span multiple heads with a different row stride.
struct rediwm_snap output_damage(const uint32_t *previous, pixman_image_t *image,
                                 struct rediwm_snap box, struct rediwm_snap dirty) {
  if (!dirty.width) return (struct rediwm_snap){0};
  int stride = pixman_image_get_stride(image) / 4;
  const uint32_t *pixels = pixman_image_get_data(image) + box.y * stride + box.x;
  int end = dirty.x + dirty.width;
  int top = dirty.y, bottom = dirty.y + dirty.height;
  size_t bytes = dirty.width * sizeof *pixels;
  while (top < bottom && !memcmp(previous + top * box.width + dirty.x,
                                 pixels + top * stride + dirty.x, bytes)) top++;
  if (top == bottom) return (struct rediwm_snap){0};
  while (bottom > top + 1 && !memcmp(previous + (bottom - 1) * box.width + dirty.x,
                                     pixels + (bottom - 1) * stride + dirty.x, bytes)) bottom--;

  // Once an edge is known, pixels inside it cannot expand the bounds.
  // A moved opaque window often establishes both edges on its first row.
  int left = end, right = dirty.x;
  for (int y = top; y < bottom; y++) {
    const uint32_t *old = previous + y * box.width;
    const uint32_t *next = pixels + y * stride;
    if (left > dirty.x && (y == top || memcmp(old + dirty.x, next + dirty.x, (left - dirty.x) * sizeof *old))) {
      int x = dirty.x;
      while (x < left && old[x] == next[x]) x++;
      left = x;
    }
    if (right < end && (y == top || memcmp(old + right, next + right, (end - right) * sizeof *old))) {
      int x = end;
      while (x > right && old[x - 1] == next[x - 1]) x--;
      right = x;
    }
    if (left == dirty.x && right == end) break;
  }
  return (struct rediwm_snap){left, top, right - left, bottom - top};
}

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
  if (!view) return;
  view->image_serial = ++server->image_serial;
  view->compared_serial = 0;
}

static bool owned_pixels(pixman_image_t *image) {
  if (!image) return false;
#ifdef REDIWM_NATIVE_GLES
  // Imported storage may still be waiting for an acquire point and its
  // CPU allocation is not populated until a software read is needed.
  const struct texture *texture = pixman_image_get_destroy_data(image);
  if (texture && texture->buffer) return false;
#endif
  return pixman_image_get_stride(image) == pixman_image_get_width(image) * 4;
}

void replace_image(struct scene_view *view, pixman_image_t *image) {
  pixman_image_t *previous = view->buffer->image;
  if (image == previous) return;
  uint64_t serial = view->image_serial;
  bool compare = serial && owned_pixels(previous) && owned_pixels(image) &&
      pixman_image_get_format(previous) == pixman_image_get_format(image) &&
      pixman_image_get_width(previous) == pixman_image_get_width(image) &&
      pixman_image_get_height(previous) == pixman_image_get_height(image);
  if (compare) {
    struct rediwm_snap box = {0, 0, pixman_image_get_width(image), pixman_image_get_height(image)};
    view->changed_pixels = output_damage(pixman_image_get_data(previous), image, box, box);
  }
  rediwm_buffer_set_image(view->buffer, image);
  // The difference is valid only against this exact predecessor. A
  // second replacement before render falls back to the full draw.
  if (compare) view->compared_serial = serial;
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

static bool same_layout(const struct draw_state *old, const struct scene_draw *draw) {
  const struct draw_state next = current(draw);
  return old->image &&
      !memcmp(&old->target, &next.target, sizeof next.target) &&
      old->width == next.width && old->height == next.height &&
      !memcmp(&old->source, &next.source, sizeof next.source) &&
      old->color.transfer == next.color.transfer && old->color.wide == next.color.wide &&
      !memcmp(&old->matrix, &next.matrix, sizeof next.matrix) &&
      rediwm_content_equal(&old->content, &next.content);
}

void damage_include(struct rediwm_snap *bounds, struct rediwm_snap box) {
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

static bool changed_area(const struct draw_state *old, const struct scene_draw *draw,
                         struct rediwm_snap *area) {
  const struct scene_view *view = draw->view;
  if (!same_layout(old, draw)) return false;
  if (view->image_serial == old->image) return true;
  if (view->compared_serial != old->image) return false;
  struct rediwm_snap patch = view->changed_pixels;
  if (!patch.width) return true;

  // A pixel-aligned crop can be translated exactly. With resampling
  // or rotation the entire visible footprint remains conservative.
  const struct rediwm_source_box box = old->content.src_box;
  const struct surface_layout source = draw->source;
  const struct rediwm_snap target = draw->target;
  if (old->content.transform != WL_OUTPUT_TRANSFORM_NORMAL || box.x || box.y ||
      box.width != old->width || box.height != old->height ||
      source.dest_width != target.width || source.dest_height != target.height) return false;
  patch = damage_local((struct rediwm_snap){source.x, source.y, target.width, target.height}, patch);
  patch.x += target.x;
  patch.y += target.y;
  damage_include(area, patch);
  return true;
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
      while (before && after && old[before - 1].image == draws[after - 1].view->image_serial &&
             same_layout(&old[before - 1], &draws[after - 1])) {
        before--;
        after--;
      }
    }
    for (size_t i = 0; i < before || i < after; i++) {
      if (i < before && i < after && changed_area(&old[i], &draws[i], &damage)) continue;
      if (i < before) damage_include(&damage, old[i].target);
      if (i < after) damage_include(&damage, draws[i].target);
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
  return damage_local(draw->target, area).width > 0;
}

// Only unmasked XRGB images sampled inside the source can establish
// coverage. Ignore client opaque-region hints. The full input tree and
// window capture stack stay intact even for a completely hidden client.
static bool opaque(const struct scene_view *view) {
  const struct rediwm_content *content = &view->item.content;
  const struct rediwm_source_box box = content->src_box;
  return content->opacity == 1.f && !view->mask &&
         pixman_image_get_format(view->buffer->image) == PIXMAN_x8r8g8b8 &&
         content->transform == WL_OUTPUT_TRANSFORM_NORMAL &&
         !box.x && !box.y && box.width == view->item.width && box.height == view->item.height;
}

void cull_covered(struct server *server) {
  struct scene_draw *draws = server->draws.data;
  size_t count = server->draws.size / sizeof *draws;
  pixman_region32_t covered;
  pixman_region32_init(&covered);
  bool valid = true;
  for (size_t i = count; i > 0; i--) {
    struct scene_draw *draw = &draws[i - 1];
    struct rediwm_snap box = draw->target;
    pixman_box32_t rect = {box.x, box.y, box.x + box.width, box.y + box.height};
    if (valid && pixman_region32_contains_rectangle(&covered, &rect) == PIXMAN_REGION_IN) {
      draw->view = NULL;
      continue;
    }
    draw->view->visible_outputs |= 1u << draw->head;
    if (valid && opaque(draw->view))
      valid = pixman_region32_union_rect(&covered, &covered, box.x, box.y, box.width, box.height);
  }
  pixman_region32_fini(&covered);
  size_t kept = 0;
  for (size_t i = 0; i < count; i++) {
    if (!draws[i].view) continue;
    if (kept != i) draws[kept] = draws[i];
    kept++;
  }
  server->draws.size = kept * sizeof *draws;
}

// Keep placement and output membership based on geometry. When only
// another part of a spanning window is visible, pace on a visible head.
unsigned pacing_head(const struct scene_view *view) {
  if (view->visible_outputs && !(view->visible_outputs & (1u << view->primary))) {
    for (unsigned i = 0; i < MAX_HEADS; i++)
      if (view->visible_outputs & (1u << i)) return i;
  }
  return view->primary;
}
