// Native surface transactions. Like node_subsurface_tree.c, visit the
// children below a surface, the surface itself, then the children above.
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

void tree_init(struct surface *surface) {
  wl_list_init(&surface->committed_frames);
  wl_list_init(&surface->pending_feedback);
  wl_list_init(&surface->feedback);
  wl_list_init(&surface->children);
  wl_list_init(&surface->placements);
  wl_list_init(&surface->below);
  wl_list_init(&surface->above);
  wl_list_init(&surface->applied_link);
}

static void stack_tree(struct surface *surface, struct surface *root) {
  if (!surface->base || !surface->image) return;
  if (surface != root) {
    surface->x = surface->parent->x + surface->relative_x;
    surface->y = surface->parent->y + surface->relative_y;
  }
  surface->root = root;
  struct surface *child;
  wl_list_for_each(child, &surface->below, applied_link) stack_tree(child, root);
  wl_list_insert(surface->server->stack.prev, &surface->stack_link);
  wl_list_for_each(child, &surface->above, applied_link) stack_tree(child, root);
}

void tree_stack(struct server *server) {
  struct surface *surface;
  wl_list_init(&server->stack);
  wl_list_for_each(surface, &server->surfaces, link) surface->root = NULL;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->top) stack_tree(surface, surface);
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

static void discard(struct update *update) {
  if (!update) return;
  struct placement *position, *next;
  wl_list_for_each_safe(position, next, &update->placements, link) drop_placement(position);
  discard_frames(&update->frames);
  discard_feedback(&update->feedback);
  if (update->image) pixman_image_unref(update->image);
  pixman_region32_fini(&update->input);
  free(update);
}

static void append(struct wl_list *destination, struct wl_list *source) {
  wl_list_insert_list(destination->prev, source);
  wl_list_init(source);
}

// A second synchronized commit replaces the content and positions, but
// callbacks and earlier child commits must survive until the parent applies.
static struct update *merge(struct update *older, struct update *newer) {
  if (!older) return newer;
  if (!newer) return older;
  newer->dirty |= older->dirty;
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
  if (update->attached && !surface->subsurface) {
    if (update->image) {
      surface->x += update->dx;
      surface->y += update->dy;
    } else {
      surface->x = surface->y = 0;
    }
  }
  if (surface->image) pixman_image_unref(surface->image);
  surface->image = update->image;
  update->image = NULL;
  surface->width = update->width;
  surface->height = update->height;
  surface->matrix = update->matrix;
  if (surface->image && !pixman_image_set_transform(surface->image, &update->matrix))
    wl_resource_post_no_memory(surface->base);
  dirty |= surface->opacity != update->opacity;
  apply_opacity(surface, update->opacity);
  surface->limited = update->limited;
  pixman_region32_fini(&surface->input);
  surface->input = update->input;
  pixman_region32_init(&update->input);
  append(&surface->committed_frames, &update->frames);
  discard_feedback(&surface->feedback);
  append(&surface->feedback, &update->feedback);
  dirty |= !wl_list_empty(&surface->feedback);

  struct placement *position;
  wl_list_for_each(position, &update->placements, link) {
    struct surface *child = position->child;
    struct wl_list *siblings = position->above ? &surface->above : &surface->below;
    wl_list_remove(&child->applied_link);
    wl_list_insert(siblings->prev, &child->applied_link);
    child->relative_x = position->x;
    child->relative_y = position->y;
    if (position->dependency) {
      dirty |= apply(child, position->dependency);
      position->dependency = NULL;
    }
  }
  discard(update);
  return dirty;
}

static void present(struct server *server, bool dirty) {
  if (dirty) repaint(server);
  else if (server->sync_focus) server->sync_focus(server->seat);
  if (!dirty) schedule_callbacks(server);
}

static bool ready_to_sample(struct update *update) {
  struct server *server = update->owner->server;
  if (!server->sample_ready) return true;
  if (update->image && !server->sample_ready(update->image)) return false;
  struct placement *position;
  wl_list_for_each(position, &update->placements, link)
    if (position->dependency && !ready_to_sample(position->dependency)) return false;
  return true;
}

// Preserve commit order within each window tree without letting a delayed
// acquire point stall clients in other trees.
void tree_resume(struct server *server) {
  if (!server->publish || server->failed || wl_list_empty(&server->transactions)) return;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) surface->blocked = false;
  struct update *update, *next;
  wl_list_for_each_safe(update, next, &server->transactions, queue) {
    struct surface *root = update->owner;
    while (root->parent) root = root->parent;
    if (root->blocked) continue;
    if (!ready_to_sample(update)) {
      root->blocked = true;
      continue;
    }
    wl_list_remove(&update->queue);
    present(server, apply(update->owner, update));
  }
}

void tree_cancel(struct surface *surface) {
  struct update *update, *next;
  wl_list_for_each_safe(update, next, &surface->server->transactions, queue) {
    if (update->owner != surface) continue;
    wl_list_remove(&update->queue);
    discard(update);
  }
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
  update->attached = surface->attached;
  update->dx = surface->dx;
  update->dy = surface->dy;
  update->opacity = surface->pending_opacity;
  update->limited = surface->pending_limited;
  update->dirty = dirty || surface->children_dirty;
  surface->children_dirty = false;
  if (surface->latest) update->image = pixman_image_ref(surface->latest);
  if (!resolve_geometry(surface, update)) return discard(update);
  if ((update->limited && !pixman_region32_copy(&update->input, &surface->pending_input)) ||
      !capture_children(surface, update)) {
    discard(update);
    return wl_resource_post_no_memory(surface->base);
  }
  append(&update->frames, &surface->frames);
  append(&update->feedback, &surface->pending_feedback);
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
  wl_list_remove(&surface->applied_link);
  wl_list_init(&surface->applied_link);
  surface->parent = NULL;
  discard(surface->cached);
  surface->cached = NULL;
  if (surface->image) pixman_image_unref(surface->image);
  surface->image = NULL;
  if (surface->latest) pixman_image_unref(surface->latest);
  surface->latest = NULL;
}

void tree_destroy(struct surface *surface) {
  if (surface->subsurface) wl_resource_set_user_data(surface->subsurface, NULL);
  detach(surface);
  struct surface *child, *next;
  wl_list_for_each_safe(child, next, &surface->children, pending_link) detach(child);
  if (surface->root && !surface->image) repaint(surface->server);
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
  if (surface->role || surface->constructed || surface->subsurface)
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
