// A configure's placement travels with the acknowledged surface commit,
// including when an acquire fence delays the update.
#define _POSIX_C_SOURCE 200809L
#include <stdlib.h>
#include <string.h>
#include "xdg-server.h"
#include "server.h"

static void configure(struct surface *surface, struct rediwm_snap box, uint32_t edges, uint32_t state) {
  struct window_configure *entry = wl_array_add(&surface->serials, sizeof *entry);
  if (!entry) return wl_resource_post_no_memory(surface->role);
  entry->serial = wl_display_next_serial(surface->server->display);
  entry->edges = edges;
  entry->state = state;
  entry->box = box;
  if (surface->popup.resource) {
    surface->popup.configured = box;
    xdg_popup_send_configure(surface->popup.resource, box.x, box.y, box.width, box.height);
  } else {
    uint32_t flags[2];
    size_t count = 0;
    if (state) flags[count++] = state;
    if (surface->map_id && surface->map_id == surface->server->focused_window)
      flags[count++] = XDG_TOPLEVEL_STATE_ACTIVATED;
    struct wl_array states = {.size = count * sizeof flags[0], .data = flags};
    xdg_toplevel_send_configure(surface->top, box.width, box.height, &states);
  }
  xdg_surface_send_configure(surface->role, entry->serial);
  if (surface->phase == INITIAL) surface->phase = CONFIGURED;
}

// A client can skip a configure and acknowledge just the newest serial.
// Preserve any outstanding size and placement across a focus transition.
static void activation_configure(struct surface *surface) {
  struct window_configure request = surface->pending_window.ack;
  size_t count = surface->serials.size / sizeof request;
  if (count) request = ((struct window_configure *)surface->serials.data)[count - 1];
  if (request.serial)
    return configure(surface, request.box, request.edges, request.state);
  if (surface->maximized || surface->fullscreen) return window_configure(surface);
  configure(surface, (struct rediwm_snap){0}, 0, 0);
}

void window_focus(struct server *server, struct surface *target) {
  uint64_t previous = server->focused_window;
  uint64_t next = target ? target->root->map_id : 0;
  if (next == previous) return;
  server->focused_window = next;
#ifdef REDIWM_NATIVE_XWAYLAND
  if (server->xwm) xwm_focus(server, target ? target->root : NULL);
#endif
  if (target) window_owner(target->root)->last_active = next;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->base || !surface->top || !surface->map_id) continue;
    if (surface->map_id == next || surface->map_id == previous) activation_configure(surface);
  }
  desktop_windows_changed(server);
}

bool window_take_configure(struct surface *surface, uint32_t serial) {
  struct wl_array *serials = &surface->serials;
  struct window_configure *entry;
  wl_array_for_each(entry, serials) {
    if (entry->serial != serial) continue;
    surface->pending_window.ack = *entry;
    serials->size -= (entry + 1 - (struct window_configure *)serials->data) * sizeof *entry;
    memmove(serials->data, entry + 1, serials->size);
    surface->phase = ACKED;
    return true;
  }
  return false;
}

void window_ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  if (window_take_configure(wl_resource_get_user_data(resource), serial)) return;
  wl_resource_post_error(resource, XDG_SURFACE_ERROR_INVALID_SERIAL, "unexpected configure serial");
}

void window_geometry(struct wl_client *client, struct wl_resource *resource,
                     int32_t x, int32_t y, int32_t width, int32_t height) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, XDG_SURFACE_ERROR_INVALID_SIZE, "empty window geometry");
  struct rediwm_snap previous = surface->pending_window.geometry;
  surface->geometry_dirty |= previous.x != x || previous.y != y ||
                             previous.width != width || previous.height != height;
  surface->pending_window.geometry = (struct rediwm_snap){x, y, width, height};
}

struct rediwm_snap window_bounds(struct surface *surface) {
  struct rediwm_snap box = surface->window.geometry;
  if (!box.width) rediwm_buffer_size(surface->visual.buffer, &box.width, &box.height);
  box.x = rediwm_node_coordinate((int64_t)surface->tree->node.x + box.x);
  box.y = rediwm_node_coordinate((int64_t)surface->tree->node.y + box.y);
  return box;
}

static void shift_origin(struct surface *surface, int64_t dx, int64_t dy) {
  struct rediwm_node *node = &surface->tree->node;
  rediwm_node_set_position(node, rediwm_node_coordinate(node->x + dx), rediwm_node_coordinate(node->y + dy));
}

void window_apply(struct surface *surface, struct update *update) {
  const struct rediwm_snap previous = surface->window.geometry;
  // Retain the last applied mode across ordinary commits without an ack.
  if (!update->window.ack.serial) update->window.ack.state = surface->window.ack.state;
  surface->window = update->window;
  const struct window_configure *ack = &update->window.ack;
  if (!update->image) return;
  int64_t dx = (int64_t)surface->window.geometry.x - previous.x;
  int64_t dy = (int64_t)surface->window.geometry.y - previous.y;
  if (dx || dy) {
    // Popup coordinates are relative to the visible window, but their
    // scene nodes are relative to the parent surface's buffer origin.
    struct popup *popup;
    wl_list_for_each(popup, &surface->server->popups, link)
      if (popup->parent == surface) shift_origin(wl_resource_get_user_data(popup->resource), dx, dy);
    // A sized configure below already places the visible window explicitly.
    if (!ack->box.width && (surface->map_id || surface->popup.parent)) shift_origin(surface, -dx, -dy);
  }
  if (!ack->box.width) return;
  if (!ack->state && !ack->edges && !surface->maximized && !surface->fullscreen)
    surface->restore = (struct rediwm_snap){0};
  struct rediwm_snap actual = window_bounds(surface);
  int64_t x = (int64_t)ack->box.x - surface->window.geometry.x;
  int64_t y = (int64_t)ack->box.y - surface->window.geometry.y;
  if (surface->popup.parent) {
    x += surface->popup.parent->window.geometry.x;
    y += surface->popup.parent->window.geometry.y;
  }
  if (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_LEFT) x += ack->box.width - actual.width;
  if (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_TOP) y += ack->box.height - actual.height;
  rediwm_node_set_position(&surface->tree->node, rediwm_node_coordinate(x), rediwm_node_coordinate(y));
}

void window_resize(struct surface *surface, struct rediwm_snap box, uint32_t edges, bool active) {
  configure(surface, box, edges, active ? XDG_TOPLEVEL_STATE_RESIZING : 0);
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

void window_close(struct surface *surface) {
  if (!surface || !surface->root) return;
  if (surface->top) xdg_toplevel_send_close(surface->top);
#ifdef REDIWM_NATIVE_XWAYLAND
  if (surface->xwindow) xwm_close(surface);
#endif
}

static void set_title(struct wl_client *client, struct wl_resource *resource, const char *text) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->title && !strcmp(surface->title, text)) return;
  char *title = strdup(text);
  if (!title) return wl_client_post_no_memory(client);
  free(surface->title);
  surface->title = title;
  if (surface->map_id) desktop_windows_changed(surface->server);
}
static void set_app_id(struct wl_client *client, struct wl_resource *resource, const char *text) {
  struct surface *surface = wl_resource_get_user_data(resource);
  char *id = strdup(text);
  if (!id) return wl_client_post_no_memory(client);
  free(surface->app_id);
  surface->app_id = id;
  if (surface->map_id) desktop_windows_changed(surface->server);
}
bool window_fullscreen(const struct surface *surface) {
  return surface->window.ack.state == XDG_TOPLEVEL_STATE_FULLSCREEN;
}

void window_minimize(struct surface *surface) {
  while (surface->modal && surface->owner) surface = surface->owner;
  if (!surface->server->desktop_input || !surface->root || surface->minimized) return;
  popup_close_children(surface);
  surface->minimized = true;
  window_refresh(surface->server);
  repaint(surface->server);
}

static void minimize(struct wl_client *client, struct wl_resource *resource) {
  window_minimize(wl_resource_get_user_data(resource));
}
static void advertise_actions(struct surface *surface) {
  int version = wl_resource_get_version(surface->top);
  if (version >= XDG_TOPLEVEL_WM_CAPABILITIES_SINCE_VERSION) {
    uint32_t actions[] = {XDG_TOPLEVEL_WM_CAPABILITIES_MAXIMIZE, XDG_TOPLEVEL_WM_CAPABILITIES_FULLSCREEN,
                          XDG_TOPLEVEL_WM_CAPABILITIES_MINIMIZE};
    struct wl_array supported = {.data = actions, .size = sizeof actions};
    if (!surface->server->desktop_input) supported.size -= sizeof actions[0];
    xdg_toplevel_send_wm_capabilities(surface->top, &supported);
  }
  if (version >= XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE_VERSION) {
    struct rediwm_snap area = output_area(surface->owner ? surface->owner : surface, false);
    xdg_toplevel_send_configure_bounds(surface->top, area.width, area.height);
  }
}

void window_configure(struct surface *surface) {
  if (surface->popup.parent) return configure(surface, popup_placement(surface), 0, 0);
  if (surface->phase == INITIAL) advertise_actions(surface);
  uint32_t state = surface->fullscreen ? XDG_TOPLEVEL_STATE_FULLSCREEN :
                   surface->maximized ? XDG_TOPLEVEL_STATE_MAXIMIZED : 0;
  struct rediwm_snap box = surface->restore;
  if (state) box = output_area(surface, surface->fullscreen);
  // No geometric membership exists until the initial buffer. The
  // client needs the selected head's scale to allocate that buffer.
  if (!surface->visual.outputs) scale_membership(surface, 0);
  configure(surface, box, 0, state);
}

static void set_mode(struct wl_resource *resource, bool fullscreen, bool enabled) {
  struct surface *surface = wl_resource_get_user_data(resource);
  // Save the floating box once, including across maximize -> fullscreen
  // and bursts of mode requests before the first configure is applied.
  if (enabled && !surface->maximized && !surface->fullscreen && !surface->restore.width && surface->root)
    surface->restore = window_bounds(surface);
  if (fullscreen) surface->fullscreen = enabled;
  else surface->maximized = enabled;
  if (surface->phase != INITIAL) window_configure(surface);
}

static void maximize(struct wl_client *client, struct wl_resource *resource) {
  set_mode(resource, false, true);
}
static void unmaximize(struct wl_client *client, struct wl_resource *resource) {
  set_mode(resource, false, false);
}
static void fullscreen(struct wl_client *client, struct wl_resource *resource, struct wl_resource *output) {
  struct surface *surface = wl_resource_get_user_data(resource);
  surface->fullscreen_head = output ? wl_resource_get_user_data(output) : NULL;
  set_mode(resource, true, true);
}
static void unfullscreen(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  surface->fullscreen_head = NULL;
  set_mode(resource, true, false);
}
static void menu(struct wl_client *client, struct wl_resource *resource,
                 struct wl_resource *seat, uint32_t serial, int32_t x, int32_t y) {}

const struct xdg_toplevel_interface window_requests = {
      .destroy = destroy_request, .set_parent = window_parent, .set_title = set_title, .set_app_id = set_app_id,
      .show_window_menu = menu, .move = move, .resize = resize, .set_max_size = maximum,
      .set_min_size = minimum, .set_maximized = maximize, .unset_maximized = unmaximize,
      .set_fullscreen = fullscreen, .unset_fullscreen = unfullscreen, .set_minimized = minimize};
