// A configure's placement travels with the acknowledged surface commit,
// including when an acquire fence delays the update.
#define _POSIX_C_SOURCE 200809L
#include <stdlib.h>
#include <string.h>
#include "xdg-server.h"
#include "server.h"

void window_configure(struct surface *surface, struct rediwm_snap box, uint32_t edges, uint32_t state) {
  struct window_configure *entry = wl_array_add(&surface->serials, sizeof *entry);
  if (!entry) return wl_resource_post_no_memory(surface->role);
  entry->serial = wl_display_next_serial(surface->server->display);
  entry->edges = edges;
  entry->box = box;
  struct wl_array states = {.size = state ? sizeof state : 0, .data = &state};
  xdg_toplevel_send_configure(surface->top, box.width, box.height, &states);
  xdg_surface_send_configure(surface->role, entry->serial);
  if (surface->phase == INITIAL) surface->phase = CONFIGURED;
}

void window_ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct wl_array *serials = &surface->serials;
  struct window_configure *entry;
  wl_array_for_each(entry, serials) {
    if (entry->serial != serial) continue;
    surface->pending_window.ack = *entry;
    serials->size -= (entry + 1 - (struct window_configure *)serials->data) * sizeof *entry;
    memmove(serials->data, entry + 1, serials->size);
    surface->phase = ACKED;
    return;
  }
  wl_resource_post_error(resource, XDG_SURFACE_ERROR_INVALID_SERIAL, "unexpected configure serial");
}

void window_geometry(struct wl_client *client, struct wl_resource *resource,
                     int32_t x, int32_t y, int32_t width, int32_t height) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, XDG_SURFACE_ERROR_INVALID_SIZE, "empty window geometry");
  surface->pending_window.geometry = (struct rediwm_snap){x, y, width, height};
}

struct rediwm_snap window_bounds(struct surface *surface) {
  struct rediwm_snap box = surface->window.geometry;
  if (!box.width) rediwm_buffer_size(surface->visual.buffer, &box.width, &box.height);
  box.x = rediwm_node_coordinate((int64_t)surface->tree->node.x + box.x);
  box.y = rediwm_node_coordinate((int64_t)surface->tree->node.y + box.y);
  return box;
}

void window_apply(struct surface *surface, struct update *update) {
  surface->window = update->window;
  const struct window_configure *ack = &update->window.ack;
  if (!update->image || !ack->box.width) return;
  struct rediwm_snap actual = window_bounds(surface);
  int64_t x = (int64_t)ack->box.x - surface->window.geometry.x;
  int64_t y = (int64_t)ack->box.y - surface->window.geometry.y;
  if (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_LEFT) x += ack->box.width - actual.width;
  if (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_TOP) y += ack->box.height - actual.height;
  rediwm_node_set_position(&surface->tree->node, rediwm_node_coordinate(x), rediwm_node_coordinate(y));
}

void window_resize(struct surface *surface, struct rediwm_snap box, uint32_t edges, bool active) {
  window_configure(surface, box, edges, active ? XDG_TOPLEVEL_STATE_RESIZING : 0);
}

static void minimum(struct wl_client *client, struct wl_resource *resource, int32_t width, int32_t height) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (width < 0 || height < 0)
    return wl_resource_post_error(resource, XDG_TOPLEVEL_ERROR_INVALID_SIZE, "negative minimum size");
  surface->pending_window.limits.min_width = width;
  surface->pending_window.limits.min_height = height;
}

static void maximum(struct wl_client *client, struct wl_resource *resource, int32_t width, int32_t height) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (width < 0 || height < 0)
    return wl_resource_post_error(resource, XDG_TOPLEVEL_ERROR_INVALID_SIZE, "negative maximum size");
  surface->pending_window.limits.max_width = width;
  surface->pending_window.limits.max_height = height;
}

static void move(struct wl_client *client, struct wl_resource *resource,
                 struct wl_resource *seat, uint32_t serial) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->server->begin_grab) surface->server->begin_grab(surface, seat, serial, 0);
}

static void resize(struct wl_client *client, struct wl_resource *resource,
                   struct wl_resource *seat, uint32_t serial, uint32_t edges) {
  struct surface *surface = wl_resource_get_user_data(resource);
  switch (edges) {
  case XDG_TOPLEVEL_RESIZE_EDGE_NONE:
    return;
  case XDG_TOPLEVEL_RESIZE_EDGE_LEFT:
  case XDG_TOPLEVEL_RESIZE_EDGE_RIGHT:
  case XDG_TOPLEVEL_RESIZE_EDGE_TOP:
  case XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM:
  case XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT:
  case XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT:
  case XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT:
  case XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT:
    if (surface->server->begin_grab) surface->server->begin_grab(surface, seat, serial, edges);
    return;
  default:
    wl_resource_post_error(resource, XDG_TOPLEVEL_ERROR_INVALID_RESIZE_EDGE, "invalid resize edge");
  }
}

static void parent_hint(struct wl_client *client, struct wl_resource *resource, struct wl_resource *parent) {}
static void text_hint(struct wl_client *client, struct wl_resource *resource, const char *text) {}
static void set_app_id(struct wl_client *client, struct wl_resource *resource, const char *text) {
  struct surface *surface = wl_resource_get_user_data(resource);
  char *id = strdup(text);
  if (!id) return wl_client_post_no_memory(client);
  free(surface->app_id);
  surface->app_id = id;
}
static void minimize(struct wl_client *client, struct wl_resource *resource) {}
static void state_hint(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->phase != INITIAL) window_configure(surface, (struct rediwm_snap){0}, 0, 0);
}
static void fullscreen(struct wl_client *client, struct wl_resource *resource, struct wl_resource *output) {
  state_hint(client, resource);
}
static void menu(struct wl_client *client, struct wl_resource *resource,
                 struct wl_resource *seat, uint32_t serial, int32_t x, int32_t y) {}

const struct xdg_toplevel_interface window_requests = {
      .destroy = destroy_request, .set_parent = parent_hint, .set_title = text_hint, .set_app_id = set_app_id,
      .show_window_menu = menu, .move = move, .resize = resize, .set_max_size = maximum,
      .set_min_size = minimum, .set_maximized = state_hint, .unset_maximized = state_hint,
      .set_fullscreen = fullscreen, .unset_fullscreen = state_hint, .set_minimized = minimize};
