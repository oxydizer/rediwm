// Scene ownership, geometry and picking shared by both backends.
#include "node_core.h"
#include "scene_sector.h"
#include <stdlib.h>
#include <string.h>

// Keep sector validation in C when the translated binding cannot inline libc math.
bool rediwm_sector_validate(const struct rediwm_sector *s) {
  return rediwm_sector_valid(s);
}

// A change to `node`'s own state; `structural` when the tree's shape changed (nodes made,
// moved, stacked or destroyed), which the owner treats as a change of everything.
static void report(struct rediwm_node *node, bool structural) {
  struct rediwm_scene *scene = node->scene;
  if (!scene) return;
  scene->serial++;
  if (scene->changed) scene->changed(scene->changed_data, node, structural);
}
static void changed(struct rediwm_node *node) { report(node, false); }
static void structure(struct rediwm_node *node) { report(node, true); }
// The root and the layers under it are what groups hang from: a change to one of them
// touches every group below.
static bool is_layer(const struct rediwm_node *node) {
  return !node->parent || !node->parent->node.parent;
}

void rediwm_buffer_damage(struct rediwm_buffer *b, const pixman_region32_t *damage) {
  struct rediwm_scene *scene = b->node.scene;
  if (scene && scene->buffer_damaged) scene->buffer_damaged(scene->changed_data, b, damage);
  changed(&b->node);
}

static void node_init(struct rediwm_node *node, enum rediwm_node_type type, struct rediwm_tree *parent) {
  node->type = type;
  node->parent = parent;
  node->enabled = true;
  node->x = node->y = 0;
  node->data = NULL;
  node->props = node->group = node->leaf = NULL;
  wl_signal_init(&node->events.destroy);
  wl_list_init(&node->attachments);
  wl_list_init(&node->link);
  if (parent) {
    node->scene = parent->node.scene;
    wl_list_insert(parent->children.prev, &node->link);
  } else {
    node->scene = NULL;
  }
}

struct rediwm_scene *rediwm_scene_create(void (*notify)(void *, struct rediwm_node *, bool),
                                         void *data) {
  struct rediwm_scene *scene = calloc(1, sizeof(*scene));
  if (!scene) return NULL;
  node_init(&scene->tree.node, REDIWM_NODE_TREE, NULL);
  scene->tree.surface_opacity = 1;
  wl_list_init(&scene->tree.children);
  scene->tree.node.scene = scene;
  scene->changed = notify;
  scene->changed_data = data;
  return scene;
}

void rediwm_scene_destroy(struct rediwm_scene *scene) {
  if (!scene) return;
  // Nothing may call back into an owner that is already going away.
  scene->changed = NULL;
  rediwm_node_destroy(&scene->tree.node);
}

struct rediwm_tree *rediwm_tree_create(struct rediwm_tree *parent) {
  struct rediwm_tree *tree = calloc(1, sizeof(*tree));
  if (!tree) return NULL;
  node_init(&tree->node, REDIWM_NODE_TREE, parent);
  tree->surface_opacity = 1;
  wl_list_init(&tree->children);
  structure(&tree->node);
  return tree;
}

struct rediwm_rect *rediwm_rect_create(struct rediwm_tree *parent, int width, int height,
                                       const float color[4]) {
  struct rediwm_rect *rect = calloc(1, sizeof(*rect));
  if (!rect) return NULL;
  node_init(&rect->node, REDIWM_NODE_RECT, parent);
  rect->width = width;
  rect->height = height;
  memcpy(rect->color, color, sizeof(rect->color));
  structure(&rect->node);
  return rect;
}

struct rediwm_buffer *rediwm_buffer_create_bound(struct rediwm_tree *parent,
    const struct rediwm_buffer_binding *binding, void *content) {
  struct rediwm_buffer *b = calloc(1, sizeof(*b));
  if (!b) return NULL;
  node_init(&b->node, REDIWM_NODE_BUFFER, parent);
  b->opacity = b->alpha_multiplier = 1;
  b->binding = binding;
  b->transform = WL_OUTPUT_TRANSFORM_NORMAL;
  pixman_region32_init(&b->opaque_region);
  wl_list_init(&b->buffer_release.link);
  wl_list_init(&b->renderer_destroy.link);
  wl_signal_init(&b->events.outputs_update);
  wl_signal_init(&b->events.output_sample);
  wl_signal_init(&b->events.frame_done);
  if (binding) binding->init(b, content);
  structure(&b->node);
  return b;
}

void rediwm_node_destroy(struct rediwm_node *node) {
  if (!node) return;
  wl_signal_emit_mutable(&node->events.destroy, NULL);
  if (node->type == REDIWM_NODE_TREE) {
    struct rediwm_tree *tree = (struct rediwm_tree *)node;
    struct rediwm_node *child, *tmp;
    wl_list_for_each_safe(child, tmp, &tree->children, link) rediwm_node_destroy(child);
  } else if (node->type == REDIWM_NODE_BUFFER) {
    struct rediwm_buffer *b = (struct rediwm_buffer *)node;
    if (b->binding) b->binding->finish(b);
    if (b->image) pixman_image_unref(b->image);
    pixman_region32_fini(&b->opaque_region);
  }
  // Report before the node and its scene are gone; a root has no parent to tell.
  const bool shown = node->parent != NULL;
  struct rediwm_scene *scene = node->scene;
  rediwm_attachments_destroy(&node->attachments);
  wl_list_remove(&node->link);
  free(node);
  if (shown && scene && scene->changed) scene->changed(scene->changed_data, NULL, true);
}

void rediwm_node_touch(struct rediwm_node *node) { report(node, is_layer(node)); }

void rediwm_node_set_enabled(struct rediwm_node *node, bool enabled) {
  if (node->enabled == enabled) return;
  node->enabled = enabled;
  report(node, is_layer(node));
}

void rediwm_node_set_position(struct rediwm_node *node, int x, int y) {
  if (node->x == x && node->y == y) return;
  node->x = x;
  node->y = y;
  report(node, is_layer(node));
}

// Moves the node to follow `after` (a link of its parent's list, or the list head).
static void move_after(struct rediwm_node *node, struct wl_list *after) {
  wl_list_remove(&node->link);
  wl_list_insert(after, &node->link);
  structure(node);
}

void rediwm_node_raise_to_top(struct rediwm_node *node) {
  if (!node->parent || node->link.next == &node->parent->children) return;
  move_after(node, node->parent->children.prev);
}

void rediwm_node_lower_to_bottom(struct rediwm_node *node) {
  if (!node->parent || node->link.prev == &node->parent->children) return;
  move_after(node, &node->parent->children);
}

void rediwm_node_place_above(struct rediwm_node *node, struct rediwm_node *sibling) {
  if (node == sibling || !node->parent || node->parent != sibling->parent ||
      node->link.prev == &sibling->link)
    return;
  move_after(node, &sibling->link);
}

void rediwm_node_place_below(struct rediwm_node *node, struct rediwm_node *sibling) {
  if (node == sibling || !node->parent || node->parent != sibling->parent ||
      node->link.next == &sibling->link)
    return;
  move_after(node, sibling->link.prev);
}

static bool is_ancestor(const struct rediwm_node *ancestor, const struct rediwm_node *node) {
  for (const struct rediwm_tree *t = node->parent; t; t = t->node.parent)
    if (&t->node == ancestor) return true;
  return false;
}

void rediwm_node_reparent(struct rediwm_node *node, struct rediwm_tree *parent) {
  if (!node->parent || node->parent == parent) return;
  if (&parent->node == node || is_ancestor(node, &parent->node)) return;
  wl_list_remove(&node->link);
  node->parent = parent;
  wl_list_insert(parent->children.prev, &node->link);
  // A different scene keeps its own owner informed from now on.
  struct rediwm_scene *from = node->scene;
  node->scene = parent->node.scene;
  if (from && from != node->scene && from->changed) from->changed(from->changed_data, NULL, true);
  structure(node);
}

bool rediwm_node_coords(struct rediwm_node *node, int *lx, int *ly) {
  int64_t x = 0, y = 0;
  bool enabled = true;
  for (struct rediwm_node *n = node; n; n = n->parent ? &n->parent->node : NULL) {
    x += n->x;
    y += n->y;
    enabled = enabled && n->enabled;
  }
  if (lx) *lx = rediwm_node_coordinate(x);
  if (ly) *ly = rediwm_node_coordinate(y);
  return enabled;
}

bool rediwm_node_visible(const struct rediwm_node *node) {
  for (; node; node = node->parent ? &node->parent->node : NULL)
    if (!node->enabled) return false;
  return true;
}

void rediwm_rect_set_size(struct rediwm_rect *rect, int width, int height) {
  if (rect->width == width && rect->height == height) return;
  rect->width = width;
  rect->height = height;
  changed(&rect->node);
}

void rediwm_rect_set_color(struct rediwm_rect *rect, const float color[4]) {
  if (!memcmp(rect->color, color, sizeof(rect->color))) return;
  memcpy(rect->color, color, sizeof(rect->color));
  changed(&rect->node);
}

void rediwm_buffer_set_dest_size(struct rediwm_buffer *b, int width, int height) {
  if (b->dst_width == width && b->dst_height == height) return;
  b->dst_width = width;
  b->dst_height = height;
  changed(&b->node);
}

void rediwm_buffer_set_source(struct rediwm_buffer *b, struct rediwm_source_box box) {
  if (!memcmp(&b->src_box, &box, sizeof(box))) return;
  b->src_box = box;
  changed(&b->node);
}

void rediwm_buffer_set_image(struct rediwm_buffer *b, pixman_image_t *image) {
  assert(!b->binding);
  if (image == b->image) return;
  if (b->image) pixman_image_unref(b->image);
  b->image = image ? pixman_image_ref(image) : NULL;
  b->buffer_width = image ? pixman_image_get_width(image) : 0;
  b->buffer_height = image ? pixman_image_get_height(image) : 0;
  rediwm_buffer_damage(b, NULL);
}

void rediwm_buffer_set_alpha_multiplier(struct rediwm_buffer *b, float multiplier) {
  if (b->alpha_multiplier == multiplier) return;
  b->alpha_multiplier = multiplier;
  changed(&b->node);
}

void rediwm_buffer_set_opacity(struct rediwm_buffer *b, float opacity) {
  if (b->opacity == opacity) return;
  b->opacity = opacity;
  changed(&b->node);
}

void rediwm_buffer_set_filter(struct rediwm_buffer *b, uint32_t mode) {
  if (b->filter_mode == mode) return;
  b->filter_mode = mode;
  changed(&b->node);
}

void rediwm_buffer_set_contrast_effect(struct rediwm_buffer *b, uint64_t serial) {
  if (b->contrast_effect == serial) return;
  b->contrast_effect = serial;
  changed(&b->node);
}

void rediwm_buffer_set_contrast_under(struct rediwm_buffer *b, const float under[4]) {
  if (b->contrast_under[0] == under[0] && b->contrast_under[1] == under[1] &&
      b->contrast_under[2] == under[2] && b->contrast_under[3] == under[3]) return;
  memcpy(b->contrast_under, under, sizeof(b->contrast_under));
  changed(&b->node);
}

void rediwm_buffer_set_transform(struct rediwm_buffer *b, enum wl_output_transform transform) {
  if (b->transform == transform) return;
  b->transform = transform;
  changed(&b->node);
}

void rediwm_buffer_set_sector_rect(struct rediwm_buffer *b, const float rect[4]) {
  const float none[4] = {0};
  const float *next = rect ? rect : none;
  if (next[0] == b->sector_rect[0] && next[1] == b->sector_rect[1] &&
      next[2] == b->sector_rect[2] && next[3] == b->sector_rect[3]) return;
  for (int i = 0; i < 4; i++) b->sector_rect[i] = next[i];
  changed(&b->node);
}

void rediwm_buffer_set_opaque_region(struct rediwm_buffer *b, const pixman_region32_t *region) {
  if (!region) {
    if (!pixman_region32_not_empty(&b->opaque_region)) return;
    pixman_region32_clear(&b->opaque_region);
  } else {
    if (pixman_region32_equal((pixman_region32_t *)region, &b->opaque_region)) return;
    pixman_region32_copy(&b->opaque_region, region);
  }
  changed(&b->node);
}

void rediwm_buffer_size(const struct rediwm_buffer *b, int *width, int *height) {
  int w = b->dst_width, h = b->dst_height;
  if (!w || !h) {
    w = b->buffer_width;
    h = b->buffer_height;
    if (b->transform & 1) {
      const int tmp = w;
      w = h;
      h = tmp;
    }
  }
  if (width) *width = w;
  if (height) *height = h;
}

struct rediwm_node *rediwm_node_at(struct rediwm_node *node, double x, double y, double *nx, double *ny) {
  if (!node->enabled) return NULL;
  x -= node->x;
  y -= node->y;
  switch (node->type) {
  case REDIWM_NODE_TREE: {
    struct rediwm_tree *tree = (struct rediwm_tree *)node;
    for (struct wl_list *link = tree->children.prev; link != &tree->children; link = link->prev) {
      struct rediwm_node *child = wl_container_of(link, child, link);
      struct rediwm_node *hit = rediwm_node_at(child, x, y, nx, ny);
      if (hit) return hit;
    }
    return NULL;
  }
  case REDIWM_NODE_RECT: {
    struct rediwm_rect *rect = (struct rediwm_rect *)node;
    if (x < 0 || y < 0 || x >= rect->width || y >= rect->height) return NULL;
    break;
  }
  case REDIWM_NODE_BUFFER: {
    struct rediwm_buffer *b = (struct rediwm_buffer *)node;
    int width, height;
    rediwm_buffer_size(b, &width, &height);
    if (x < 0 || y < 0 || x >= width || y >= height) return NULL;
    if (b->point_accepts_input && !b->point_accepts_input(b, &x, &y)) return NULL;
    break;
  }
  }
  if (nx) *nx = x;
  if (ny) *ny = y;
  return node;
}

static void for_each_buffer(struct rediwm_node *node, int64_t x, int64_t y, rediwm_buffer_iterator fn, void *data) {
  if (!node->enabled) return;
  x += node->x;
  y += node->y;
  if (node->type == REDIWM_NODE_TREE) {
    struct rediwm_node *child;
    wl_list_for_each(child, &((struct rediwm_tree *)node)->children, link)
        for_each_buffer(child, x, y, fn, data);
  } else if (node->type == REDIWM_NODE_BUFFER) {
    fn((struct rediwm_buffer *)node, rediwm_node_coordinate(x), rediwm_node_coordinate(y), data);
  }
}

void rediwm_node_for_each_buffer(struct rediwm_node *node, rediwm_buffer_iterator fn, void *data) {
  // Relative to the node passed in, as wlr_scene_node_for_each_buffer.
  if (!node->enabled) return;
  if (node->type == REDIWM_NODE_TREE) {
    struct rediwm_node *child;
    wl_list_for_each(child, &((struct rediwm_tree *)node)->children, link)
        for_each_buffer(child, 0, 0, fn, data);
  } else if (node->type == REDIWM_NODE_BUFFER) {
    fn((struct rediwm_buffer *)node, 0, 0, data);
  }
}
