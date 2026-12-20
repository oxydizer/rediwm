// Wayland transactions stage state and ordering until commit. Applied state
// lives in RediWM's scene tree, shared by rendering and input.
#include <stdlib.h>
#include <wayland-server-protocol.h>
#include "server.h"

struct placement {
  struct wl_list link, child_link;
  struct surface *child;
  struct update *dependency;
  int32_t x, y;
  bool above;
};

// Match the displayed extent even when the X window's size is not
// divisible by the render factor. A grab can extend past either edge.
static void client_point(struct surface *surface, double *x, double *y) {
  if (!surface->xwayland) return;
  *x *= (double)surface->client_width / surface->visual.box.width;
  *y *= (double)surface->client_height / surface->visual.box.height;
}

static bool accepts_input(struct rediwm_buffer *buffer, double *x, double *y) {
  struct scene_view *view = buffer->node.data;
  struct surface *surface = view->surface;
  client_point(surface, x, y);
  return !surface->limited ||
      pixman_region32_contains_point(&surface->input, (int)*x, (int)*y, NULL);
}

bool tree_init(struct surface *surface) {
  surface->tree = rediwm_tree_create(&surface->server->scene->tree);
  if (!surface->tree) return false;
  rediwm_node_set_enabled(&surface->tree->node, false);
  surface->visual.buffer = rediwm_buffer_create_bound(surface->tree, NULL, NULL);
  if (!surface->visual.buffer) {
    rediwm_node_destroy(&surface->tree->node);
    return false;
  }
  surface->tree->node.data = surface;
  surface->visual.surface = surface;
  surface->visual.buffer->node.data = &surface->visual;
  surface->visual.buffer->point_accepts_input = accepts_input;
  rediwm_buffer_set_filter(surface->visual.buffer, REDIWM_FILTER_NEAREST);
  wl_list_init(&surface->color_feedback);
  wl_list_init(&surface->committed_frames);
  wl_list_init(&surface->submitted_frames);
  wl_list_init(&surface->pending_feedback);
  wl_list_init(&surface->feedback);
  wl_list_init(&surface->children);
  wl_list_init(&surface->placements);
  return true;
}

static void collect(struct rediwm_buffer *buffer, int x, int y, void *data) {
  struct server *server = data;
  struct scene_view *view = buffer->node.data;
  if (view->surface) {
    struct rediwm_tree *root = buffer->node.parent;
    while (root->node.parent != &server->scene->tree) root = root->node.parent;
    struct surface *owner = root->node.data;
    if (server->locker && (!owner || !owner->lock_head)) return;
    if (!server->locker && owner && owner->lock_role) return;
    view->surface->root = owner;
  } else if (server->locker && view != server->guard_view) return;
  struct rediwm_item *item = &view->item;
  item->kind = view->surface ? REDIWM_ITEM_SURFACE : REDIWM_ITEM_BUFFER;
  item->enabled = true;
  item->scale = 1;
  rediwm_item_set_buffer(item, buffer, buffer->opacity * buffer->alpha_multiplier);
  item->edges = rediwm_xform_rect((struct rediwm_xform){.scale = item->scale},
                                  x, y, item->width, item->height);
  view->box = rediwm_edges_snap(item->edges);
  wl_list_insert(server->stack.prev, &view->link);
}

void tree_stack(struct server *server) {
  struct surface *surface;
  wl_list_init(&server->stack);
  wl_list_for_each(surface, &server->surfaces, link) surface->root = NULL;
  rediwm_node_for_each_buffer(&server->scene->tree.node, collect, server);
}

bool surface_local(struct surface *surface, wl_fixed_t x, wl_fixed_t y, bool grabbed,
                   wl_fixed_t *sx, wl_fixed_t *sy) {
  double local_x, local_y;
  if (!rediwm_item_local(&surface->visual.item, surface->visual.box, surface->visual.buffer,
                         wl_fixed_to_double(x), wl_fixed_to_double(y), grabbed, &local_x, &local_y)) return false;
  if (grabbed) client_point(surface, &local_x, &local_y);
  *sx = wl_fixed_from_double(local_x);
  *sy = wl_fixed_from_double(local_y);
  return true;
}

struct surface *surface_at(struct server *server, wl_fixed_t x, wl_fixed_t y, wl_fixed_t *sx, wl_fixed_t *sy) {
  if (!output_contains(server, wl_fixed_to_double(x), wl_fixed_to_double(y))) return NULL;
  struct scene_view *view;
  wl_list_for_each_reverse(view, &server->stack, link) {
    if (!view->outputs) continue;
    if (view->surface) {
      if (view->surface->root == server->drag_icon && server->drag_icon) continue;
      if (surface_local(view->surface, x, y, false, sx, sy)) return view->surface;
    } else if (rediwm_snap_contains(view->box, wl_fixed_to_double(x), wl_fixed_to_double(y))) return NULL;
  }
  return NULL;
}

void map_content(struct surface *surface) {
  // A newly created child remains detached until its parent's commit,
  // even when its own buffer has already been applied in desync mode.
  bool attached = (surface->layer && surface->layer->head && surface->layer->current.initialized) ||
      surface->top || surface->xwindow || surface->lock_head || surface->server->drag_icon == surface || surface->tree->node.parent != &surface->server->scene->tree;
  bool enabled = surface->base && surface->visual.buffer->image && attached && !surface->minimized;
  if (enabled && !surface->map_id && is_window(surface)) {
    surface->map_id = ++surface->server->newest_window;
#ifdef REDIWM_NATIVE_XWAYLAND
    if (surface->xwindow) xwm_mapped(surface);
#endif
    if (surface->owner) window_place_dialog(surface);
    desktop_windows_changed(surface->server);
    surface->server->desktop_selected = false;
  }
  if (surface->owner && !window_visible(surface->owner)) enabled = false;
  rediwm_node_set_enabled(&surface->tree->node, enabled);
}

static bool synchronized(struct surface *surface) {
  for (; surface && surface->parent; surface = surface->parent)
    if (surface->synchronized) return true;
  return false;
}

static void discard(struct update *update);

static void drop_placement(struct placement *position) {
  wl_list_remove(&position->link);
  wl_list_remove(&position->child_link);
  discard(position->dependency);
  free(position);
}

struct pointer_rules *rules_ref(struct pointer_rules *rules) {
  if (rules) rules->refs++;
  return rules;
}

void rules_drop(struct pointer_rules *rules) {
  if (!rules || --rules->refs) return;
  pixman_region32_fini(&rules->region);
  free(rules);
}

static void discard(struct update *update) {
  if (!update) return;
  struct placement *position, *next;
  wl_list_for_each_safe(position, next, &update->placements, link) drop_placement(position);
  discard_frames(&update->frames);
  discard_feedback(&update->feedback);
  if (update->image) pixman_image_unref(update->image);
  rules_drop(update->rules);
  pixman_region32_fini(&update->input);
  free(update);
}

void append_list(struct wl_list *destination, struct wl_list *source) {
  wl_list_insert_list(destination->prev, source);
  wl_list_init(source);
}

// A second synchronized commit replaces the content and positions, but
// callbacks and earlier child commits must survive until the parent applies.
static struct update *merge(struct update *older, struct update *newer) {
  if (!older) return newer;
  if (!newer) return older;
  newer->dirty |= older->dirty;
  newer->pacing.set |= older->pacing.set;
  if (older->pacing.target > newer->pacing.target) newer->pacing.target = older->pacing.target;
  wl_list_insert_list(&newer->frames, &older->frames);
  wl_list_init(&older->frames);
  struct placement *prior, *position;
  wl_list_for_each(prior, &older->placements, link) {
    if (!prior->dependency) continue;
    wl_list_for_each(position, &newer->placements, link) {
      if (position->child != prior->child) continue;
      position->dependency = merge(prior->dependency, position->dependency);
      prior->dependency = NULL;
      break;
    }
  }
  discard(older);
  return newer;
}

static bool capture_children(struct surface *surface, struct update *update) {
  struct surface *child;
  wl_list_for_each(child, &surface->children, pending_link) {
    struct placement *position = calloc(1, sizeof *position);
    if (!position) return false;
    position->child = child;
    position->above = child->pending_above;
    position->x = child->pending_x;
    position->y = child->pending_y;
    position->dependency = child->cached;
    child->cached = NULL;
    wl_list_insert(update->placements.prev, &position->link);
    wl_list_insert(&child->placements, &position->child_link);
  }
  return true;
}

static bool apply(struct surface *surface, struct update *update) {
  bool dirty = update->dirty;
  if (update->pacing.set) {
    pacing_arm(surface);
    dirty = true;
  }
  if (update->attached && !surface->subsurface) {
    struct rediwm_node *node = &surface->tree->node;
    int64_t x = update->image ? (int64_t)node->x + update->dx : 0;
    int64_t y = update->image ? (int64_t)node->y + update->dy : 0;
    if (surface->top && !surface->map_id && update->image && surface->server->head_count) {
      x += surface->server->heads[0].box.x;
      y += surface->server->heads[0].box.y;
    }
    rediwm_node_set_position(node, rediwm_node_coordinate(x), rediwm_node_coordinate(y));
  }
  surface->client_width = update->client_width;
  surface->client_height = update->client_height;
  replace_image(&surface->visual, update->image);
  rediwm_buffer_set_dest_size(surface->visual.buffer, update->width, update->height);
  if (surface->top || surface->popup.parent) window_apply(surface, update);
#ifdef REDIWM_NATIVE_XWAYLAND
  if (update->xserial) {
    surface->xserial = update->xserial;
    xwm_associate(surface);
  }
#endif
  if (surface->layer) {
    layer_apply(surface, update);
    dirty |= update->image != NULL;
  }
  if (surface->lock_head)
    rediwm_node_set_position(&surface->tree->node, surface->lock_head->box.x, surface->lock_head->box.y);
  map_content(surface);
  rediwm_buffer_set_source(surface->visual.buffer, update->source);
  rediwm_buffer_set_transform(surface->visual.buffer, update->transform);
  if (update->image && !pixman_image_set_transform(update->image, &update->matrix))
    wl_resource_post_no_memory(surface->base);
  dirty |= color_apply(surface, update);
  dirty |= surface->opacity != update->opacity;
  apply_opacity(surface, update->opacity);
  if (dirty && surface->cursor_commit)
    surface->cursor_commit(surface, update->attached ? update->dx : 0, update->attached ? update->dy : 0);
  if (update->rules && surface->constraint && update->rules->generation == surface->constraint_generation) {
    rules_drop(surface->pointer_rules);
    surface->pointer_rules = rules_ref(update->rules);
  }
  surface->limited = update->limited;
  pixman_region32_fini(&surface->input);
  surface->input = update->input;
  pixman_region32_init(&update->input);
  append_list(&surface->committed_frames, &update->frames);
  discard_feedback(&surface->feedback);
  append_list(&surface->feedback, &update->feedback);
  dirty |= !wl_list_empty(&surface->feedback);

  struct rediwm_node *previous = NULL;
  struct rediwm_node *content = &surface->visual.buffer->node;
  struct placement *position;
  wl_list_for_each(position, &update->placements, link) {
    struct surface *child = position->child;
    struct rediwm_node *node = &child->tree->node;
    rediwm_node_reparent(node, surface->tree);
    rediwm_node_set_position(node, position->x, position->y);
    if (position->above && content) {
      if (previous) rediwm_node_place_above(content, previous);
      else rediwm_node_lower_to_bottom(content);
      previous = content;
      content = NULL;
    }
    if (previous) rediwm_node_place_above(node, previous);
    else rediwm_node_lower_to_bottom(node);
    previous = node;
    map_content(child);
    if (position->dependency) {
      dirty |= apply(child, position->dependency);
      position->dependency = NULL;
    }
  }
  if (content && previous) rediwm_node_place_above(content, previous);
  discard(update);
  return dirty && !surface->cursor_role;
}

static void present(struct server *server, bool dirty) {
  if (dirty) repaint(server);
  else if (server->sync_focus) server->sync_focus(server->seat);
  if (!dirty) schedule_callbacks(server);
}

static bool ready_to_sample(struct update *update, uint64_t now, uint64_t *deadline) {
  struct server *server = update->owner->server;
  uint64_t target = pacing_target(update, now);
  if (target > now) {
    if (!*deadline || target < *deadline) *deadline = target;
    return false;
  }
  if (server->sample_ready && update->image && !server->sample_ready(update->image)) return false;
  struct placement *position;
  wl_list_for_each(position, &update->placements, link)
    if (position->dependency && !ready_to_sample(position->dependency, now, deadline)) return false;
  return true;
}

// Preserve commit order within each window tree without letting a delayed
// acquire point stall clients in other trees.
void tree_resume(struct server *server) {
  if (!server->publish || server->failed || wl_list_empty(&server->transactions)) return;
  struct surface *surface;
  uint64_t now = frame_time_ns(), deadline = 0;
  wl_list_for_each(surface, &server->surfaces, link) surface->blocked = false;
  struct update *update, *next;
  wl_list_for_each_safe(update, next, &server->transactions, queue) {
    struct surface *root = update->owner;
    while (root->parent) root = root->parent;
    if (root->blocked) continue;
    if (!ready_to_sample(update, now, &deadline)) {
      root->blocked = true;
      continue;
    }
    wl_list_remove(&update->queue);
    present(server, apply(update->owner, update));
  }
  pacing_schedule(server, deadline);
}

void tree_cancel(struct surface *surface) {
  struct update *update, *next;
  wl_list_for_each_safe(update, next, &surface->server->transactions, queue) {
    if (update->owner != surface) continue;
    wl_list_remove(&update->queue);
    discard(update);
  }
  if (wl_list_empty(&surface->server->transactions)) pacing_schedule(surface->server, 0);
}

static void enqueue(struct update *update) {
  struct server *server = update->owner->server;
  wl_list_insert(server->transactions.prev, &update->queue);
}

void tree_commit(struct surface *surface, bool dirty) {
  struct update *update = calloc(1, sizeof *update);
  if (!update) return wl_resource_post_no_memory(surface->base);
  wl_list_init(&update->frames);
  wl_list_init(&update->feedback);
  wl_list_init(&update->placements);
  pixman_region32_init(&update->input);
  update->owner = surface;
  update->pacing = surface->pending_pacing;
  surface->pending_pacing = (struct pacing){0};
  if (synchronized(surface)) update->pacing.wait = false;
  update->rules = rules_ref(surface->pending_rules);
  if (surface->layer) update->layer = surface->layer->pending;
  update->color = surface->pending_color;
  update->window = surface->pending_window;
  update->xserial = surface->pending_xserial;
  surface->pending_xserial = 0;
  // A client may acknowledge the initial configure in a bufferless commit.
  // Keep its placement until a buffer can use it or a newer ack replaces it.
  if (surface->latest) surface->pending_window.ack = (struct window_configure){0};
  update->attached = surface->attached;
  update->dx = surface->dx;
  update->dy = surface->dy;
  update->opacity = surface->pending_opacity;
  update->limited = surface->pending_limited;
  update->dirty = dirty || surface->children_dirty || update->window.ack.box.width;
  surface->children_dirty = false;
  if (surface->latest) update->image = pixman_image_ref(surface->latest);
  if (!resolve_geometry(surface, update) || !lock_validate(surface, update)) return discard(update);
  if ((update->limited && !pixman_region32_copy(&update->input, &surface->pending_input)) ||
      !capture_children(surface, update)) {
    discard(update);
    return wl_resource_post_no_memory(surface->base);
  }
  append_list(&update->frames, &surface->frames);
  append_list(&update->feedback, &surface->pending_feedback);
  update = merge(surface->cached, update);
  if (synchronized(surface)) {
    surface->cached = update;
    return;
  }
  surface->cached = NULL;
  enqueue(update);
  tree_resume(surface->server);
}

// Removing synchronization can release a whole branch, including descendants
// that only inherited synchronization from this surface.
static void flush_branch(struct surface *surface) {
  if (surface->cached) {
    enqueue(surface->cached);
    surface->cached = NULL;
  }
  struct surface *child;
  wl_list_for_each(child, &surface->children, pending_link)
    if (!child->synchronized) flush_branch(child);
}

static void detach(struct surface *surface) {
  tree_cancel(surface);
  if (!surface->parent) return;
  struct placement *position, *next;
  wl_list_for_each_safe(position, next, &surface->placements, child_link) drop_placement(position);
  wl_list_remove(&surface->pending_link);
  rediwm_node_set_enabled(&surface->tree->node, false);
  rediwm_node_reparent(&surface->tree->node, &surface->server->scene->tree);
  surface->parent = NULL;
  discard(surface->cached);
  surface->cached = NULL;
  rediwm_buffer_set_image(surface->visual.buffer, NULL);
  if (surface->latest) pixman_image_unref(surface->latest);
  surface->latest = NULL;
}

void tree_destroy(struct surface *surface) {
  if (surface->subsurface) wl_resource_set_user_data(surface->subsurface, NULL);
  detach(surface);
  struct surface *child, *next;
  wl_list_for_each_safe(child, next, &surface->children, pending_link) detach(child);
  if (surface->root && !surface->visual.buffer->image) repaint(surface->server);
  tree_resume(surface->server);
}

static void role_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->subsurface = NULL;
  detach(surface);
  repaint(surface->server);
  tree_resume(surface->server);
}

static void set_position(struct wl_client *client, struct wl_resource *resource, int32_t x, int32_t y) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface || !surface->parent) return;
  if (surface->pending_x != x || surface->pending_y != y) surface->parent->children_dirty = true;
  surface->pending_x = x;
  surface->pending_y = y;
}

static void place(struct wl_resource *resource, struct wl_resource *reference, bool above) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct surface *sibling = wl_resource_get_user_data(reference);
  if (!surface || !surface->parent) return;
  struct surface *parent = surface->parent;
  if (sibling == surface || (sibling != parent && sibling->parent != parent))
    return wl_resource_post_error(resource, WL_SUBSURFACE_ERROR_BAD_SURFACE, "invalid sibling");
  parent->children_dirty = true;
  wl_list_remove(&surface->pending_link);
  if (sibling == parent) {
    surface->pending_above = above;
    struct surface *child;
    wl_list_for_each(child, &parent->children, pending_link) {
      if (child->pending_above) {
        wl_list_insert(child->pending_link.prev, &surface->pending_link);
        return;
      }
    }
    wl_list_insert(parent->children.prev, &surface->pending_link);
  } else {
    surface->pending_above = sibling->pending_above;
    wl_list_insert(above ? &sibling->pending_link : sibling->pending_link.prev, &surface->pending_link);
  }
}

static void place_above(struct wl_client *client, struct wl_resource *resource, struct wl_resource *sibling) {
  place(resource, sibling, true);
}

static void place_below(struct wl_client *client, struct wl_resource *resource, struct wl_resource *sibling) {
  place(resource, sibling, false);
}

static void set_sync(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface) surface->synchronized = true;
}

static void set_desync(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface || !surface->synchronized) return;
  surface->synchronized = false;
  if (!synchronized(surface)) {
    flush_branch(surface);
    tree_resume(surface->server);
  }
}

static void get_subsurface(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                           struct wl_resource *base, struct wl_resource *parent_base) {
  static const struct wl_subsurface_interface requests = {
    .destroy = destroy_request, .set_position = set_position, .place_above = place_above,
    .place_below = place_below, .set_sync = set_sync, .set_desync = set_desync};
  struct surface *surface = wl_resource_get_user_data(base);
  struct surface *parent = wl_resource_get_user_data(parent_base);
  if (surface->role || surface->lock_role || surface->cursor_role || surface->drag_role || surface->constructed || surface->subsurface)
    return wl_resource_post_error(manager, WL_SUBCOMPOSITOR_ERROR_BAD_SURFACE, "surface already has role");
  for (struct surface *ancestor = parent; ancestor; ancestor = ancestor->parent)
    if (ancestor == surface)
      return wl_resource_post_error(manager, WL_SUBCOMPOSITOR_ERROR_BAD_PARENT, "cycle in surface tree");
  surface->subsurface = create_resource(client, id, &wl_subsurface_interface, &requests, surface, role_gone);
  if (!surface->subsurface) return;
  surface->parent = parent;
  parent->children_dirty = true;
  surface->was_child = true;
  surface->pending_x = surface->pending_y = 0;
  surface->pending_above = surface->synchronized = true;
  wl_list_insert(parent->children.prev, &surface->pending_link);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_subcompositor_interface requests = {
    .destroy = destroy_request, .get_subsurface = get_subsurface};
  create_resource(client, id, &wl_subcompositor_interface, &requests, NULL, NULL);
}

bool init_subcompositor(struct server *server) {
  return wl_global_create(server->display, &wl_subcompositor_interface, 1, server, bind_manager) != NULL;
}
