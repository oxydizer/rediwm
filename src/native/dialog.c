// Transient xdg and X11 toplevels have independent scene trees. Unlike subsurfaces
// and popups their owner can change and they can outlive it.
#include <stdlib.h>
#include "xdg-server.h"
#include "xdg-dialog-server.h"
#include "server.h"

struct surface *window_owner(struct surface *surface) {
  while (surface->owner) surface = surface->owner;
  return surface;
}

bool window_visible(struct surface *surface) {
  for (; surface; surface = surface->owner)
    if (surface->minimized || !surface->base || !is_window(surface) || !surface->visual.buffer->image) return false;
  return true;
}

struct surface *window_modal(struct surface *surface) {
  for (;;) {
    struct surface *child, *next = NULL;
    wl_list_for_each(child, &surface->server->surfaces, link) {
      if (child->owner == surface && child->modal && child->map_id && window_visible(child) &&
          (!next || child->map_id > next->map_id)) next = child;
    }
    if (!next) return surface;
    surface = next;
  }
}

void window_refresh(struct server *server) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (surface->x_unmanaged) {
      map_content(surface);
      continue;
    }
    if (!is_window(surface) || !surface->map_id) continue;
    bool visible = window_visible(surface);
    if (!visible) popup_close_children(surface);
    rediwm_node_set_enabled(&surface->tree->node, visible);
  }
  desktop_windows_changed(server);
}

// Place every owner beneath its lowest descendant. Walking the ancestors
// of a moved node preserves the invariant even for nested transients.
static void order_owners(struct surface *surface) {
  while (surface->owner) {
    struct rediwm_node *node = &surface->tree->node;
    struct rediwm_node *owner = &surface->owner->tree->node;
    struct wl_list *link = node->link.prev;
    while (link != &node->parent->children && link != &owner->link) link = link->prev;
    if (link == &owner->link) break;
    rediwm_node_place_below(owner, node);
    surface = surface->owner;
  }
}

void window_raise(struct surface *surface) {
  struct server *server = surface->server;
  struct surface *root = window_owner(surface), *item;
  rediwm_node_raise_to_top(&root->tree->node);
  wl_list_for_each(item, &server->surfaces, link)
    if (item->owner && window_owner(item) == root) rediwm_node_raise_to_top(&item->tree->node);
  if (surface != root) rediwm_node_raise_to_top(&surface->tree->node);
  wl_list_for_each(item, &server->surfaces, link)
    if (item->owner && window_owner(item) == root) order_owners(item);
}

bool window_set_owner(struct surface *surface, struct surface *owner) {
  for (struct surface *ancestor = owner; ancestor; ancestor = ancestor->owner)
    if (ancestor == surface) return false;
  if (owner && !owner->map_id) owner = NULL;
  if (surface->owner == owner) return true;
  surface->owner = owner;
  if (surface->map_id) {
    if (surface->server->focused_window == surface->map_id) window_owner(surface)->last_active = surface->map_id;
    order_owners(surface);
    window_refresh(surface->server);
  }
  return true;
}

void window_parent(struct wl_client *client, struct wl_resource *resource, struct wl_resource *parent) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct surface *owner = parent ? wl_resource_get_user_data(parent) : NULL;
  struct surface *previous = surface->owner;
  if (!window_set_owner(surface, owner))
    return wl_resource_post_error(resource, XDG_TOPLEVEL_ERROR_INVALID_PARENT, "cyclic window owner");
  if (surface->map_id && previous != surface->owner) repaint(surface->server);
}

void window_unparent(struct surface *surface) {
  if (!surface->map_id && !surface->owner) return;
  struct server *server = surface->server;
  if (surface->map_id && surface->owner && server->focused_window == surface->map_id)
    server->pending_focus = surface->owner->map_id;
  struct surface *child;
  wl_list_for_each(child, &server->surfaces, link)
    if (child->owner == surface) child->owner = surface->owner;
  surface->owner = NULL;
  window_refresh(server);
}

static int32_t center(int origin, int extent, int size, int start, int available) {
  int64_t at = (int64_t)origin + (extent - size) / 2;
  if (at + size > (int64_t)start + available) at = (int64_t)start + available - size;
  return at < start ? start : rediwm_node_coordinate(at);
}

void window_place_dialog(struct surface *surface) {
  struct server *server = surface->server;
  struct surface *owner = surface->owner;
  // X clients position their transients in X root coordinates.
  if (!surface->xwindow && !surface->fullscreen && !surface->maximized) {
    struct rediwm_snap parent = window_bounds(owner), box = window_bounds(surface);
    struct rediwm_snap area = output_area(owner, window_fullscreen(owner));
    int64_t x = center(parent.x, parent.width, box.width, area.x, area.width);
    int64_t y = center(parent.y, parent.height, box.height, area.y, area.height);
    rediwm_node_set_position(&surface->tree->node,
        rediwm_node_coordinate(x - surface->window.geometry.x),
        rediwm_node_coordinate(y - surface->window.geometry.y));
  }
  order_owners(surface);
  if (server->focused_window == owner->map_id) server->pending_focus = surface->map_id;
}

static void set_modal(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->modal = true;
  if (surface->map_id && surface->owner) repaint(surface->server);
}

static void unset_modal(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface) surface->modal = false;
}

static void dialog_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->modal = false;
  surface->dialog = NULL;
}

static void get_dialog(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *top) {
  static const struct xdg_dialog_v1_interface requests = {
    .destroy = destroy_request, .set_modal = set_modal, .unset_modal = unset_modal};
  struct surface *surface = wl_resource_get_user_data(top);
  if (surface->dialog)
    return wl_resource_post_error(manager, XDG_WM_DIALOG_V1_ERROR_ALREADY_USED, "dialog already exists");
  surface->dialog = create_resource(client, id, &xdg_dialog_v1_interface, &requests, surface, dialog_gone);
}

static void bind_dialog(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct xdg_wm_dialog_v1_interface requests = {
    .destroy = destroy_request, .get_xdg_dialog = get_dialog};
  create_resource(client, id, &xdg_wm_dialog_v1_interface, &requests, data, NULL);
}

bool init_dialogs(struct server *server) {
  return wl_global_create(server->display, &xdg_wm_dialog_v1_interface, 1, server, bind_dialog) != NULL;
}
