// Stable xdg-shell positioners and popup roles. Popup trees inherit their
// parent's transform but commit independently of wl_subsurface state.
#include <stdlib.h>
#include "xdg-server.h"
#include "server.h"

static void positioner_gone(struct wl_resource *resource) {
  free(wl_resource_get_user_data(resource));
}

static void size(struct wl_client *client, struct wl_resource *resource, int32_t width, int32_t height) {
  if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, XDG_POSITIONER_ERROR_INVALID_INPUT, "empty popup size");
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->width = width;
  rules->height = height;
}

static void anchor_rect(struct wl_client *client, struct wl_resource *resource,
                        int32_t x, int32_t y, int32_t width, int32_t height) {
  if (width < 0 || height < 0)
    return wl_resource_post_error(resource, XDG_POSITIONER_ERROR_INVALID_INPUT, "negative anchor");
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->anchor_rect = (struct rediwm_snap){x, y, width, height};
}

static void anchor(struct wl_client *client, struct wl_resource *resource, uint32_t value) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  if (value > XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT)
    return wl_resource_post_error(resource, XDG_POSITIONER_ERROR_INVALID_INPUT, "unknown anchor");
  rules->anchor = value;
}

static void gravity(struct wl_client *client, struct wl_resource *resource, uint32_t value) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  if (value > XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT)
    return wl_resource_post_error(resource, XDG_POSITIONER_ERROR_INVALID_INPUT, "unknown gravity");
  rules->gravity = value;
}

static void offset(struct wl_client *client, struct wl_resource *resource, int32_t dx, int32_t dy) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->dx = dx;
  rules->dy = dy;
}

static void constraints(struct wl_client *client, struct wl_resource *resource, uint32_t value) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->adjustments = value;
}

static void reactive(struct wl_client *client, struct wl_resource *resource) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->reactive = true;
}

static void parent_size(struct wl_client *client, struct wl_resource *resource, int32_t width, int32_t height) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->parent_width = width;
  rules->parent_height = height;
}

static void parent_configure(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  struct positioner *rules = wl_resource_get_user_data(resource);
  rules->parent_serial = serial;
}

void create_positioner(struct wl_client *client, struct wl_resource *shell, uint32_t id) {
  static const struct xdg_positioner_interface requests = {.destroy = destroy_request, .set_size = size,
    .set_anchor_rect = anchor_rect, .set_anchor = anchor, .set_gravity = gravity,
    .set_offset = offset, .set_constraint_adjustment = constraints,
    .set_reactive = reactive, .set_parent_size = parent_size, .set_parent_configure = parent_configure};
  struct positioner *rules = calloc(1, sizeof *rules);
  if (!rules) return wl_client_post_no_memory(client);
  if (!create_version(client, id, wl_resource_get_version(shell), &xdg_positioner_interface,
                      &requests, rules, positioner_gone)) free(rules);
}

// Gravity and anchor have the same protocol values.
static int direction(uint32_t value, bool vertical) {
  switch (value) {
    case XDG_POSITIONER_ANCHOR_TOP: return vertical ? -1 : 0;
    case XDG_POSITIONER_ANCHOR_BOTTOM: return vertical ? 1 : 0;
    case XDG_POSITIONER_ANCHOR_LEFT: return vertical ? 0 : -1;
    case XDG_POSITIONER_ANCHOR_RIGHT: return vertical ? 0 : 1;
    case XDG_POSITIONER_ANCHOR_TOP_LEFT: return -1;
    case XDG_POSITIONER_ANCHOR_TOP_RIGHT: return vertical ? -1 : 1;
    case XDG_POSITIONER_ANCHOR_BOTTOM_LEFT: return vertical ? 1 : -1;
    case XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT: return 1;
    default: return 0;
  }
}

static int64_t point(int edge, int64_t length) {
  return edge < 0 ? 0 : edge > 0 ? length : length / 2;
}

static int32_t place_axis(const struct positioner *rules, bool vertical, int64_t origin,
                          int64_t start, int64_t end, int32_t *extent) {
  struct rediwm_snap rect = rules->anchor_rect;
  int64_t base = origin + (vertical ? rect.y : rect.x) + (vertical ? rules->dy : rules->dx);
  int64_t length = vertical ? rect.height : rect.width;
  int side = direction(rules->anchor, vertical);
  int pull = direction(rules->gravity, vertical);
  int64_t pos = base + point(side, length) - point(-pull, *extent);
  uint32_t flags = vertical ? rules->adjustments >> 1 : rules->adjustments;
  if ((pos < start || pos + *extent > end) && (flags & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X)) {
    int64_t flipped = base + point(-side, length) - point(pull, *extent);
    if (flipped >= start && flipped + *extent <= end) pos = flipped;
  }
  if (flags & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X) {
    if (*extent > end - start) pos = pull < 0 ? end - *extent : start;
    else if (pos < start) pos = start;
    else if (pos + *extent > end) pos = end - *extent;
  }
  if (flags & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_X) {
    int64_t far = pos + *extent;
    if (far > end) far = end;
    if (pos < start) pos = start;
    if (pos >= end) pos = end - 1;
    *extent = far > pos ? (int32_t)(far - pos) : 1;
  }
  return rediwm_node_coordinate(pos - origin);
}

// A client can position against a configure before committing its new
// parent buffer, including a resize pinned to the right or bottom edge.
static struct rediwm_snap parent_origin(struct surface *parent, const struct positioner *rules) {
  struct rediwm_snap origin = parent->window.geometry;
  int x, y;
  rediwm_node_coords(&parent->tree->node, &x, &y);
  origin.x = rediwm_node_coordinate((int64_t)x + origin.x);
  origin.y = rediwm_node_coordinate((int64_t)y + origin.y);
  if (!rules->parent_serial || !parent->top) return origin;
  const struct window_configure *ack = &parent->pending_window.ack;
  struct window_configure *queued;
  wl_array_for_each(queued, &parent->serials)
    if (queued->serial == rules->parent_serial) ack = queued;
  if (ack->serial != rules->parent_serial || !ack->box.width) return origin;
  origin = ack->box;
  if (rules->parent_width > 0 && (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_LEFT))
    origin.x = rediwm_node_coordinate((int64_t)origin.x + origin.width - rules->parent_width);
  if (rules->parent_height > 0 && (ack->edges & XDG_TOPLEVEL_RESIZE_EDGE_TOP))
    origin.y = rediwm_node_coordinate((int64_t)origin.y + origin.height - rules->parent_height);
  return origin;
}

struct rediwm_snap popup_placement(struct surface *surface) {
  struct surface *parent = surface->popup.parent;
  struct server *server = surface->server;
  struct rediwm_snap area = server->work_area;
  if (!area.width || (parent->root && window_fullscreen(parent->root)))
    area = (struct rediwm_snap){0, 0, pixman_image_get_width(server->output), pixman_image_get_height(server->output)};
  struct positioner *rules = &surface->popup.rules;
  struct rediwm_snap origin = parent_origin(parent, rules);
  struct rediwm_snap box = {.width = rules->width, .height = rules->height};
  box.x = place_axis(rules, false, origin.x, area.x, area.x + area.width, &box.width);
  box.y = place_axis(rules, true, origin.y, area.y, area.y + area.height, &box.height);
  return box;
}

void popup_refresh(struct server *server) {
  struct popup *popup;
  wl_list_for_each_reverse(popup, &server->popups, link) {
    struct surface *surface = wl_resource_get_user_data(popup->resource);
    if (surface->phase == INITIAL || !popup->rules.reactive) continue;
    struct rediwm_snap next = popup_placement(surface), last = popup->configured;
    if (last.x != next.x || last.y != next.y || last.width != next.width || last.height != next.height)
      window_configure(surface);
  }
}

void popup_detach(struct surface *surface) {
  if (!surface->popup.parent) return;
  wl_list_remove(&surface->popup.link);
  surface->popup.parent = NULL;
  rediwm_node_set_enabled(&surface->tree->node, false);
  rediwm_node_reparent(&surface->tree->node, &surface->server->scene->tree);
}

static void send_done(void *data) {
  struct popup *popup = data;
  popup->dismiss = NULL;
  xdg_popup_send_popup_done(popup->resource);
}

static void done(struct surface *surface) {
  // Repaint resolves pointer and keyboard leave before popup_done lets
  // the client destroy its wl_surface from inside the event handler.
  popup_detach(surface);
  struct wl_event_loop *loop = wl_display_get_event_loop(surface->server->display);
  surface->popup.dismiss = wl_event_loop_add_idle(loop, send_done, &surface->popup);
  if (!surface->popup.dismiss) wl_resource_post_no_memory(surface->popup.resource);
}

void popup_close_children(struct surface *surface) {
  // Newest first, so descendants always leave before their parent.
  struct popup *popup, *next;
  wl_list_for_each_safe(popup, next, &surface->server->popups, link) {
    for (struct surface *ancestor = popup->parent; ancestor; ancestor = ancestor->popup.parent) {
      if (ancestor != surface) continue;
      done(wl_resource_get_user_data(popup->resource));
      break;
    }
  }
}

void popup_dismiss(struct surface *surface) {
  popup_close_children(surface);
  done(surface);
  repaint(surface->server);
}

struct surface *popup_grab(struct server *server) {
  struct popup *popup;
  wl_list_for_each(popup, &server->popups, link)
    if (popup->grabbed) return wl_resource_get_user_data(popup->resource);
  return NULL;
}

static void grab(struct wl_client *client, struct wl_resource *resource, struct wl_resource *binding, uint32_t serial) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface->popup.parent) return;
  if (surface->phase != INITIAL || surface->popup.grabbed)
    return wl_resource_post_error(resource, XDG_POPUP_ERROR_INVALID_GRAB, "popup already committed or grabbed");
  struct server *server = surface->server;
  struct surface *current = popup_grab(server);
  if ((current && current != surface->popup.parent) || (!current && !surface->popup.parent->top))
    return wl_resource_post_error(surface->shell, XDG_WM_BASE_ERROR_NOT_THE_TOPMOST_POPUP, "invalid popup stack");
  if (!server->allow_popup || !server->allow_popup(surface, binding, serial)) return popup_dismiss(surface);
  surface->popup.grabbed = true;
}

static bool valid(struct surface *surface, const struct positioner *rules) {
  if (rules->width && rules->anchor_rect.width && rules->anchor_rect.height) return true;
  wl_resource_post_error(surface->shell, XDG_WM_BASE_ERROR_INVALID_POSITIONER, "incomplete positioner");
  return false;
}

static void reposition(struct wl_client *client, struct wl_resource *resource,
                       struct wl_resource *positioner, uint32_t token) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct positioner *rules = wl_resource_get_user_data(positioner);
  if (!surface->popup.parent || !valid(surface, rules)) return;
  surface->popup.rules = *rules;
  xdg_popup_send_repositioned(resource, token);
  window_configure(surface);
}

void get_popup(struct wl_client *client, struct wl_resource *role, uint32_t id,
               struct wl_resource *parent_role, struct wl_resource *positioner) {
  static const struct xdg_popup_interface requests = {.destroy = destroy_request, .grab = grab, .reposition = reposition};
  struct surface *surface = wl_resource_get_user_data(role);
  struct surface *parent = parent_role ? wl_resource_get_user_data(parent_role) : NULL;
  struct positioner *rules = wl_resource_get_user_data(positioner);
  if (surface->constructed)
    return wl_resource_post_error(role, XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
  if (!parent || (!parent->top && !parent->popup.parent))
    return wl_resource_post_error(surface->shell, XDG_WM_BASE_ERROR_INVALID_POPUP_PARENT, "missing popup parent");
  if (!valid(surface, rules)) return;
  surface->popup.resource = create_version(client, id, wl_resource_get_version(role), &xdg_popup_interface,
                                            &requests, surface, resource_gone);
  if (!surface->popup.resource) return;
  surface->constructed = true;
  surface->popup.rules = *rules;
  surface->popup.parent = parent;
  wl_list_insert(&surface->server->popups, &surface->popup.link);
  rediwm_node_reparent(&surface->tree->node, parent->tree);
}
