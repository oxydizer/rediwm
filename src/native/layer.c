// Layer state follows the same commit queue and acquire fences as windows.
#include <stdlib.h>
#include <string.h>
#include "server.h"
#include "layer-shell-server.h"

enum { BACKGROUND = ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND, BOTTOM = ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
       TOP = ZWLR_LAYER_SHELL_V1_LAYER_TOP, OVERLAY = ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY };
enum { NORTH = ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP, SOUTH = ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM,
       WEST = ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT, EAST = ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT };

extern void native_layer_layout(const struct rediwm_snap *, struct rediwm_snap *,
                                const struct layer_request *, bool, struct rediwm_snap *);

static uint32_t exclusive_edge(struct layer_request request) {
  if (request.edge) return request.edge;
  switch (request.anchor) {
    case NORTH: case NORTH | WEST | EAST: return NORTH;
    case SOUTH: case SOUTH | WEST | EAST: return SOUTH;
    case WEST: case WEST | NORTH | SOUTH: return WEST;
    case EAST: case EAST | NORTH | SOUTH: return EAST;
    default: return 0;
  }
}

static void place(struct surface *surface, struct rediwm_snap *area) {
  struct layer *layer = surface->layer;
  struct layer_request request = layer->current.request;
  request.edge = exclusive_edge(request);
  struct rediwm_snap box;
  native_layer_layout(&layer->head->box, area, &request, surface->visual.buffer->image != NULL, &box);
  rediwm_node_set_position(&surface->tree->node, box.x, box.y);
  if (layer->configured.width == box.width && layer->configured.height == box.height) return;
  struct window_configure *entry = wl_array_add(&surface->serials, sizeof *entry);
  if (!entry) return wl_resource_post_no_memory(layer->role);
  layer->configured = box;
  *entry = (struct window_configure){.serial = wl_display_next_serial(surface->server->display), .box = box};
  zwlr_layer_surface_v1_send_configure(layer->role, entry->serial, box.width, box.height);
  if (surface->phase == INITIAL) surface->phase = CONFIGURED;
}

void layer_arrange(struct server *server, bool resizing) {
  if (!server->publish) return;
  struct surface *surface;
  for (unsigned i = 0; i < server->head_count; i++) {
    struct output_head *head = &server->heads[i];
    struct rediwm_snap usable = !i && server->work_area.width ? server->work_area : head->box;
    // Reserve from overlay down in creation order, then place the rest.
    for (int level = OVERLAY; level >= -1; level--) {
      wl_list_for_each(surface, &server->surfaces, link) {
        struct layer *layer = surface->layer;
        if (!layer || layer->head != head || !layer->current.initialized) continue;
        struct layer_request request = layer->current.request;
        int pass = request.zone > 0 && exclusive_edge(request) ? (int)layer->current.level : -1;
        if (pass == level) place(surface, &usable);
      }
    }
    if (!memcmp(&head->usable, &usable, sizeof usable)) continue;
    head->usable = usable;
    if (!resizing) wl_list_for_each(surface, &server->surfaces, link)
      if (surface->top && surface->maximized && !surface->fullscreen &&
          surface->phase != INITIAL && surface->visual.primary == i) window_configure(surface);
  }
}

void layer_order(struct server *server) {
  struct surface *surface;
  for (int level = BOTTOM; level >= BACKGROUND; level--)
    wl_list_for_each_reverse(surface, &server->surfaces, link)
      if (surface->layer && surface->layer->current.level == (unsigned)level)
        rediwm_node_lower_to_bottom(&surface->tree->node);
  for (unsigned level = TOP; level <= OVERLAY; level++)
    wl_list_for_each(surface, &server->surfaces, link)
      if (surface->layer && surface->layer->current.level == level)
        rediwm_node_raise_to_top(&surface->tree->node);
}

struct surface *layer_keyboard(struct server *server) {
  struct scene_view *view;
  wl_list_for_each_reverse(view, &server->stack, link) {
    struct surface *root = view->surface ? view->surface->root : NULL;
    if (root && root->layer && root->layer->current.level >= TOP &&
        root->layer->current.keyboard == ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) return root;
  }
  return NULL;
}

bool layer_accepts_focus(struct surface *surface) {
  return !surface->layer || surface->layer->current.keyboard != ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE;
}

static void reset(struct surface *surface) {
  struct layer *layer = surface->layer;
  popup_close_children(surface);
  layer->configured = (struct rediwm_snap){0};
  layer->pending = (struct layer_state){.level = layer->initial_level};
  surface->phase = INITIAL;
  wl_array_release(&surface->serials);
  wl_array_init(&surface->serials);
}

bool layer_commit(struct surface *surface) {
  struct layer *layer = surface->layer;
  if (!layer || !layer->head) return true;
  if (surface->attached && !surface->pending && surface->latest) {
    reset(surface);
    return true;
  }
  struct layer_request request = layer->pending.request;
  if ((!request.width && (request.anchor & (WEST | EAST)) != (WEST | EAST)) ||
      (!request.height && (request.anchor & (NORTH | SOUTH)) != (NORTH | SOUTH))) {
    wl_resource_post_error(layer->role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SIZE, "missing stretch anchors");
    return false;
  }
  if (request.edge && !(request.edge & request.anchor)) {
    wl_resource_post_error(layer->role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE, "edge is not anchored");
    return false;
  }
  if (surface->pending && surface->phase != ACKED) {
    wl_resource_post_error(layer->role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "configure first");
    return false;
  }
  layer->pending.initialized = true;
  return true;
}

void layer_apply(struct surface *surface, struct update *update) {
  surface->layer->current = update->layer;
  layer_arrange(surface->server, false);
}

void layer_forget(struct surface *surface) {
  if (!surface->layer) return;
  wl_resource_set_user_data(surface->layer->role, NULL);
  surface->server->layer_count--;
  free(surface->layer);
  surface->layer = NULL;
  layer_arrange(surface->server, false);
}

void layer_output_gone(struct output_head *head) {
  struct surface *surface;
  wl_list_for_each(surface, &head->server->surfaces, link) {
    if (!surface->layer || surface->layer->head != head) continue;
    surface->layer->head = NULL;
    rediwm_node_set_enabled(&surface->tree->node, false);
    popup_close_children(surface);
    zwlr_layer_surface_v1_send_closed(surface->layer->role);
  }
}

static void gone(struct wl_resource *role) {
  struct surface *surface = wl_resource_get_user_data(role);
  if (!surface) return;
  tree_cancel(surface);
  reset(surface);
  layer_forget(surface);
  rediwm_node_set_enabled(&surface->tree->node, false);
  repaint(surface->server);
}

static struct layer_state *pending(struct wl_resource *role) {
  struct surface *surface = wl_resource_get_user_data(role);
  return surface && surface->layer->head ? &surface->layer->pending : NULL;
}

static void size(struct wl_client *client, struct wl_resource *role, uint32_t width, uint32_t height) {
  struct layer_state *state = pending(role);
  if (!state) return;
  if (width > INT32_MAX || height > INT32_MAX)
    return wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SIZE, "size is too large");
  state->request.width = width;
  state->request.height = height;
}

static void anchor(struct wl_client *client, struct wl_resource *role, uint32_t edges) {
  if (edges & ~(NORTH | SOUTH | WEST | EAST))
    return wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_ANCHOR, "invalid anchor");
  if (pending(role)) pending(role)->request.anchor = edges;
}

static void edge(struct wl_client *client, struct wl_resource *role, uint32_t value) {
  if (value && value != NORTH && value != SOUTH && value != WEST && value != EAST)
    return wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE, "invalid edge");
  if (pending(role)) pending(role)->request.edge = value;
}

static void zone(struct wl_client *client, struct wl_resource *role, int32_t value) {
  if (pending(role)) pending(role)->request.zone = value;
}

static void margin(struct wl_client *client, struct wl_resource *role, int32_t top, int32_t right,
                   int32_t bottom, int32_t left) {
  struct layer_state *state = pending(role);
  if (!state) return;
  state->request.top = top;
  state->request.right = right;
  state->request.bottom = bottom;
  state->request.left = left;
}

static void keyboard(struct wl_client *client, struct wl_resource *role, uint32_t value) {
  if (value > ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND ||
      (value == ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND &&
       wl_resource_get_version(role) < ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND_SINCE_VERSION))
    return wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_KEYBOARD_INTERACTIVITY, "invalid keyboard mode");
  if (pending(role)) pending(role)->keyboard = value;
}

static void level(struct wl_client *client, struct wl_resource *role, uint32_t value) {
  if (value > OVERLAY) return wl_resource_post_error(role, ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
  if (pending(role)) pending(role)->level = value;
}

static void ack(struct wl_client *client, struct wl_resource *role, uint32_t serial) {
  if (!pending(role)) return;
  if (!window_take_configure(wl_resource_get_user_data(role), serial))
    wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "unknown configure");
}

static void popup(struct wl_client *client, struct wl_resource *role, struct wl_resource *resource) {
  if (!pending(role)) return;
  struct surface *child = wl_resource_get_user_data(resource);
  if (child->popup.parent || child->committed)
    return wl_resource_post_error(role, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "popup already assigned");
  popup_attach(child, wl_resource_get_user_data(role));
}

static void get_layer(struct wl_client *client, struct wl_resource *shell, uint32_t id,
                      struct wl_resource *base, struct wl_resource *output, uint32_t level_id, const char *name) {
  static const struct zwlr_layer_surface_v1_interface requests = {
    .set_size = size, .set_anchor = anchor, .set_exclusive_zone = zone, .set_margin = margin,
    .set_keyboard_interactivity = keyboard, .get_popup = popup, .ack_configure = ack,
    .destroy = destroy_request, .set_layer = level, .set_exclusive_edge = edge};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->constructed || surface->role || surface->was_child || surface->lock_role ||
      surface->cursor_role || surface->drag_role)
    return wl_resource_post_error(shell, ZWLR_LAYER_SHELL_V1_ERROR_ROLE, "surface already has role");
  if (surface->committed || surface->attached)
    return wl_resource_post_error(shell, ZWLR_LAYER_SHELL_V1_ERROR_ALREADY_CONSTRUCTED, "initial commit required");
  if (level_id > OVERLAY)
    return wl_resource_post_error(shell, ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
  struct layer *layer = calloc(1, sizeof *layer);
  if (!layer) return wl_client_post_no_memory(client);
  layer->role = create_version(client, id, wl_resource_get_version(shell),
                               &zwlr_layer_surface_v1_interface, &requests, surface, gone);
  if (!layer->role) return free(layer);
  surface->server->layer_count++;
  surface->layer = layer;
  surface->constructed = surface->layer_role = true;
  layer->pending.level = layer->initial_level = level_id;
  layer->head = output ? wl_resource_get_user_data(output) :
                surface->server->head_count ? &surface->server->heads[0] : NULL;
  if (!layer->head) zwlr_layer_surface_v1_send_closed(layer->role);
}

static void bind_layer(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwlr_layer_shell_v1_interface requests = {
    .get_layer_surface = get_layer, .destroy = destroy_request};
  create_version(client, id, version, &zwlr_layer_shell_v1_interface, &requests, data, NULL);
}

bool layer_init(struct server *server) {
  return wl_global_create(server->display, &zwlr_layer_shell_v1_interface, 5, server, bind_layer) != NULL;
}
