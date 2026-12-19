// Private rootless Xwayland connection. The supervisor owns the X listener
// and process lifetime. Only its Wayland socket may bind xwayland_shell_v1.
#define _POSIX_C_SOURCE 200809L
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xcb/composite.h>
#include "desktop.h"
#include "xselection.h"
#include "server.h"
#include "xwayland-shell-server.h"

struct xwm {
  struct server *server;
  struct wl_listener gone;
  struct wl_event_source *source, *deadline;
  struct wl_list windows;
  xcb_connection_t *connection;
  struct xselections *selections;
  xcb_atom_t serial, protocols, delete_window, net_state, modal;
  uint64_t last_serial;
  bool scale_locked;
  xcb_window_t root;
  int ready, wm;
};

struct xwindow {
  struct wl_list link;
  xcb_window_t id, transient_for;
  bool modal, mapped, override_redirect;
  uint64_t serial;
  struct surface *surface;
  int x, y;
  char *title, *app;
};

static struct xwindow *find(struct xwm *wm, xcb_window_t id) {
  struct xwindow *window;
  wl_list_for_each(window, &wm->windows, link) if (window->id == id) return window;
  return NULL;
}

static void detach(struct xwindow *window) {
  window->mapped = false;
  window->serial = 0;
  struct surface *surface = window->surface;
  if (!surface) return;
  window_unparent(surface);
  window->surface = NULL;
  surface->xwindow = NULL;
  surface->x_unmanaged = false;
  surface->map_id = surface->last_active = 0;
  surface->minimized = false;
  rediwm_node_set_enabled(&surface->tree->node, false);
  desktop_windows_changed(surface->server);
  repaint(surface->server);
}

static void drop(struct xwindow *window) {
  detach(window);
  wl_list_remove(&window->link);
  free(window->title);
  free(window->app);
  free(window);
}

void xwm_forget(struct surface *surface) {
  if (surface->xrole) wl_resource_set_user_data(surface->xrole, NULL);
  if (surface->xwindow) {
    surface->xwindow->surface = NULL;
    surface->xwindow->serial = 0;
    surface->xwindow = NULL;
    surface->x_unmanaged = false;
  }
}

static void metadata(struct xwindow *window) {
  struct surface *surface = window->surface;
  if (!surface || surface->x_unmanaged) return;
  free(surface->title);
  free(surface->app_id);
  surface->title = strdup(window->title ? window->title : "X11");
  surface->app_id = strdup(window->app ? window->app : "X11");
  desktop_windows_changed(surface->server);
}

// X properties and committed Wayland images can arrive in either order.
// Store XIDs while either surface is absent. Only link live mappings.
static bool update_owner(struct xwm *wm, struct xwindow *window) {
  struct surface *surface = window->surface;
  if (!surface) return false;
  struct xwindow *parent = find(wm, window->transient_for);
  struct surface *previous = surface->owner;
  if (!window_set_owner(surface, parent ? parent->surface : NULL)) return false;
  if (surface->x_unmanaged && previous != surface->owner) map_content(surface);
  return previous != surface->owner;
}

void xwm_mapped(struct surface *surface) {
  struct xwm *wm = surface->server->xwm;
  struct xwindow *window = surface->xwindow, *child;
  update_owner(wm, window);
  wl_list_for_each(child, &wm->windows, link)
    if (child->transient_for == window->id) update_owner(wm, child);
}

enum state_action { STATE_REMOVE, STATE_ADD, STATE_TOGGLE, STATE_READ };

// Keep unrelated EWMH state atoms intact when the toolkit changes
// modality after map. The initial state arrives as a window property.
static void modal_state(struct xwm *wm, struct xwindow *window, enum state_action action) {
  xcb_get_property_cookie_t cookie = xcb_get_property(wm->connection, false, window->id, wm->net_state,
                                                       XCB_ATOM_ATOM, 0, 1024);
  xcb_get_property_reply_t *reply = xcb_get_property_reply(wm->connection, cookie, NULL);
  if (!reply) return;
  if (reply->bytes_after || (reply->type != XCB_NONE && (reply->type != XCB_ATOM_ATOM || reply->format != 32))) {
    free(reply);
    return;
  }
  xcb_atom_t *atoms = xcb_get_property_value(reply);
  uint32_t others = 0;
  for (uint32_t i = 0; i < reply->value_len; i++)
    if (atoms[i] != wm->modal) atoms[others++] = atoms[i];
  bool modal = others != reply->value_len;
  if (action != STATE_READ) {
    bool wanted = action == STATE_TOGGLE ? !modal : action == STATE_ADD;
    if (wanted && !modal)
      xcb_change_property(wm->connection, XCB_PROP_MODE_APPEND, window->id, wm->net_state,
                          XCB_ATOM_ATOM, 32, 1, &wm->modal);
    else if (!wanted && modal)
      xcb_change_property(wm->connection, XCB_PROP_MODE_REPLACE, window->id, wm->net_state,
                          XCB_ATOM_ATOM, 32, others, atoms);
    modal = wanted;
  }
  free(reply);
  window->modal = modal;
  if (window->surface && window->surface->modal != modal) {
    window->surface->modal = modal;
    repaint(wm->server);
  }
}

// Only read properties on the X dispatch path. xcb_wait_for_reply may
// queue further events, which that same dispatch loop will drain.
static void property(struct xwm *wm, struct xwindow *window, xcb_atom_t atom) {
  if (atom == wm->net_state) return modal_state(wm, window, STATE_READ);
  if (atom != XCB_ATOM_WM_NAME && atom != XCB_ATOM_WM_CLASS && atom != XCB_ATOM_WM_TRANSIENT_FOR) return;
  xcb_get_property_cookie_t cookie = xcb_get_property(wm->connection, false, window->id, atom,
                                                       XCB_GET_PROPERTY_TYPE_ANY, 0, 1024);
  xcb_get_property_reply_t *reply = xcb_get_property_reply(wm->connection, cookie, NULL);
  if (!reply) return;
  size_t length = xcb_get_property_value_length(reply);
  char *value = xcb_get_property_value(reply);
  if (atom == XCB_ATOM_WM_TRANSIENT_FOR) {
    window->transient_for = XCB_NONE;
    if (reply->type == XCB_ATOM_WINDOW && reply->format == 32 && length == sizeof(xcb_window_t))
      memcpy(&window->transient_for, value, sizeof window->transient_for);
    free(reply);
    if (update_owner(wm, window)) repaint(wm->server);
    return;
  }
  char **field = atom == XCB_ATOM_WM_NAME ? &window->title : &window->app;
  if (atom == XCB_ATOM_WM_CLASS && length) {
    size_t skip = strnlen(value, length) + 1;
    if (skip < length) { value += skip; length -= skip; }
  }
  free(*field);
  *field = length && reply->format == 8 ? strndup(value, length) : NULL;
  free(reply);
  metadata(window);
}

static void position(struct xwindow *window) {
  struct surface *surface = window->surface;
  struct rediwm_snap layout = surface->server->logical;
  struct rediwm_snap offset = {.x = window->x, .y = window->y};
  native_x11_geometry(&offset, surface->server->x11_scale, false);
  rediwm_node_set_position(&surface->tree->node, layout.x + offset.x, layout.y + offset.y);
}

static void attach(struct xwindow *window, struct surface *surface) {
  if (!window->mapped || window->surface || surface->xwindow) return;
  window->surface = surface;
  surface->xwindow = window;
  surface->x_unmanaged = window->override_redirect;
  if (surface->x_unmanaged) update_owner(surface->server->xwm, window);
  surface->modal = window->modal;
  metadata(window);
  position(window);
  // The first committed image can already be waiting on the Wayland side.
  map_content(surface);
}

void xwm_associate(struct surface *surface) {
  struct xwindow *window;
  wl_list_for_each(window, &surface->server->xwm->windows, link)
    if (window->serial == surface->xserial) return attach(window, surface);
}

void xwm_focus(struct server *server, struct surface *target) {
  struct xwm *wm = server->xwm;
  if (!wm->connection) return;
  xcb_window_t id = XCB_NONE;
  if (target && target->xwindow) {
    id = target->xwindow->id;
    // Mirror scene order in X so focusing an owner cannot cover a
    // transient that the compositor still shows above that owner.
    uint32_t above = XCB_STACK_MODE_ABOVE;
    struct rediwm_node *node;
    wl_list_for_each(node, &server->scene->tree.children, link) {
      if (node->type != REDIWM_NODE_TREE || !node->enabled) continue;
      struct surface *member = node->data;
      if (member && member->xwindow)
        xcb_configure_window(wm->connection, member->xwindow->id, XCB_CONFIG_WINDOW_STACK_MODE, &above);
    }
  }
  xcb_set_input_focus(wm->connection, XCB_INPUT_FOCUS_POINTER_ROOT, id, XCB_CURRENT_TIME);
  xcb_flush(wm->connection);
}

void xwm_close(struct surface *surface) {
  struct xwm *wm = surface->server->xwm;
  xcb_client_message_event_t message = {
    .response_type = XCB_CLIENT_MESSAGE, .format = 32, .window = surface->xwindow->id,
    .type = wm->protocols, .data.data32 = {wm->delete_window, XCB_CURRENT_TIME}};
  xcb_send_event(wm->connection, false, message.window, 0, (const char *)&message);
  xcb_flush(wm->connection);
}

// Resolve the role from each map, including windows that changed
// override-redirect while unmapped and therefore bypass MapRequest.
static void associate_mapped(struct xwm *wm, struct xwindow *window) {
  if (!window->mapped || !window->serial || window->surface) return;
  struct surface *surface;
  wl_list_for_each(surface, &wm->server->surfaces, link) {
    if (surface->xserial != window->serial || !surface->base) continue;
    attach(window, surface);
    repaint(wm->server);
    return;
  }
}

static void event(struct xwm *wm, xcb_generic_event_t *raw) {
  xcb_connection_t *connection = wm->connection;
  struct xwindow *window;
  switch (raw->response_type & 0x7f) {
    case XCB_CREATE_NOTIFY: {
      xcb_create_notify_event_t *create = (void *)raw;
      window = calloc(1, sizeof *window);
      if (!window) return;
      window->id = create->window;
      window->x = create->x;
      window->y = create->y;
      wl_list_insert(&wm->windows, &window->link);
      uint32_t mask = XCB_EVENT_MASK_PROPERTY_CHANGE;
      xcb_change_window_attributes(connection, window->id, XCB_CW_EVENT_MASK, &mask);
      break;
    }
    case XCB_MAP_REQUEST: {
      window = find(wm, ((xcb_map_request_event_t *)raw)->window);
      if (!window) return;
      property(wm, window, wm->net_state);
      property(wm, window, XCB_ATOM_WM_TRANSIENT_FOR);
      property(wm, window, XCB_ATOM_WM_NAME);
      property(wm, window, XCB_ATOM_WM_CLASS);
      xcb_map_window(connection, window->id);
      break;
    }
    case XCB_MAP_NOTIFY: {
      xcb_map_notify_event_t *map = (void *)raw;
      window = find(wm, map->window);
      if (!window) return;
      window->mapped = true;
      window->override_redirect = map->override_redirect;
      if (window->override_redirect) property(wm, window, XCB_ATOM_WM_TRANSIENT_FOR);
      associate_mapped(wm, window);
      break;
    }
    case XCB_PROPERTY_NOTIFY: {
      xcb_property_notify_event_t *change = (void *)raw;
      window = find(wm, change->window);
      if (window) property(wm, window, change->atom);
      break;
    }
    case XCB_CONFIGURE_REQUEST: {
      xcb_configure_request_event_t *request = (void *)raw;
      xcb_configure_window_value_list_t values = {.x = request->x, .y = request->y,
        .width = request->width, .height = request->height};
      uint16_t geometry = XCB_CONFIG_WINDOW_X | XCB_CONFIG_WINDOW_Y |
                          XCB_CONFIG_WINDOW_WIDTH | XCB_CONFIG_WINDOW_HEIGHT;
      xcb_configure_window_aux(connection, request->window, request->value_mask & geometry, &values);
      break;
    }
    case XCB_CONFIGURE_NOTIFY: {
      xcb_configure_notify_event_t *configure = (void *)raw;
      window = find(wm, configure->window);
      if (!window) return;
      window->x = configure->x;
      window->y = configure->y;
      if (window->surface) {
        position(window);
        repaint(wm->server);
      }
      break;
    }
    case XCB_CLIENT_MESSAGE: {
      xcb_client_message_event_t *message = (void *)raw;
      if (message->format != 32) return;
      window = find(wm, message->window);
      if (!window) return;
      if (message->type == wm->net_state && message->data.data32[0] <= STATE_TOGGLE &&
          (message->data.data32[1] == wm->modal || message->data.data32[2] == wm->modal))
        return modal_state(wm, window, message->data.data32[0]);
      if (message->type != wm->serial || window->surface) return;
      window->serial = message->data.data32[0] | ((uint64_t)message->data.data32[1] << 32);
      associate_mapped(wm, window);
      break;
    }
    case XCB_UNMAP_NOTIFY:
      window = find(wm, ((xcb_unmap_notify_event_t *)raw)->window);
      if (window) detach(window);
      break;
    case XCB_DESTROY_NOTIFY:
      window = find(wm, ((xcb_destroy_notify_event_t *)raw)->window);
      if (window) {
        struct xwindow *child;
        wl_list_for_each(child, &wm->windows, link)
          if (child->transient_for == window->id) child->transient_for = XCB_NONE;
        drop(window);
      }
      break;
  }
}

static int dispatch(int fd, uint32_t mask, void *data) {
  struct xwm *wm = data;
  xcb_generic_event_t *raw;
  while ((raw = xcb_poll_for_event(wm->connection))) {
    xselections_event(wm->selections, raw);
    event(wm, raw);
    free(raw);
  }
  xcb_flush(wm->connection);
  if (xcb_connection_has_error(wm->connection) || mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) {
    wl_event_source_remove(wm->source);
    wm->source = NULL;
    if (wm->server->xwayland) wl_client_destroy(wm->server->xwayland);
  }
  return 0;
}

xcb_atom_t xwm_atom(xcb_connection_t *connection, const char *name) {
  xcb_intern_atom_cookie_t cookie = xcb_intern_atom(connection, false, strlen(name), name);
  xcb_intern_atom_reply_t *reply = xcb_intern_atom_reply(connection, cookie, NULL);
  if (!reply) return XCB_NONE;
  xcb_atom_t atom = reply->atom;
  free(reply);
  return atom;
}

// Density can settle after the first parent configure. Once a client
// creates an X surface its coordinates must remain stable until restart.
void xwm_refresh_scale(struct server *server) {
  struct xwm *wm = server->xwm;
  if (!wm || wm->scale_locked) return;
  uint32_t highest = SCALE_UNIT;
  for (unsigned i = 0; i < server->head_count; i++)
    if (server->heads[i].mode.scale > highest) highest = server->heads[i].mode.scale;
  const struct desktop_host *host = server->desktop_input;
  struct x11_settings settings = {.scale = 1};
  host->x11_settings(host->context, highest, &settings);
  server->x11_scale = settings.scale;
  if (wm->connection && settings.length) {
    xcb_change_property(wm->connection, XCB_PROP_MODE_REPLACE, wm->root,
                        XCB_ATOM_RESOURCE_MANAGER, XCB_ATOM_STRING, 8, settings.length, settings.resources);
    xcb_flush(wm->connection);
  }
}

static int startup_timeout(void *data) {
  struct xwm *wm = data;
  desktop_session_failed(wm->server);
  return 0;
}

static int start(int fd, uint32_t mask, void *data) {
  struct xwm *wm = data;
  char number[32];
  ssize_t count = read(fd, number, sizeof number - 1);
  wl_event_source_remove(wm->source);
  wm->source = NULL;
  close(wm->ready);
  wm->ready = -1;
  if (count <= 0 || !wm->server->xwayland) goto fail;
  if (wm->server->awaiting_x11) {
    if (count < 2 || number[count - 1] != '\n') goto fail;
    number[count - 1] = 0;
    if (strspn(number, "0123456789") != (size_t)count - 1) goto fail;
  }
  wm->connection = xcb_connect_to_fd(wm->wm, NULL);
  wm->wm = -1;
  xcb_connection_t *connection = wm->connection;
  if (xcb_connection_has_error(connection)) goto fail;
  xcb_window_t root = xcb_setup_roots_iterator(xcb_get_setup(connection)).data->root;
  wm->root = root;
  xwm_refresh_scale(wm->server);
  uint32_t events = XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY | XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT;
  xcb_change_window_attributes(connection, root, XCB_CW_EVENT_MASK, &events);
  xcb_composite_redirect_subwindows(connection, root, XCB_COMPOSITE_REDIRECT_MANUAL);
  wm->serial = xwm_atom(connection, "WL_SURFACE_SERIAL");
  wm->protocols = xwm_atom(connection, "WM_PROTOCOLS");
  wm->delete_window = xwm_atom(connection, "WM_DELETE_WINDOW");
  wm->net_state = xwm_atom(connection, "_NET_WM_STATE");
  wm->modal = xwm_atom(connection, "_NET_WM_STATE_MODAL");
  if (!wm->serial || !wm->protocols || !wm->delete_window || !wm->net_state || !wm->modal) goto fail;
  // Xwayland defers accepting ordinary clients until a WM owns WM_S0.
  xcb_window_t owner = xcb_generate_id(connection);
  xcb_create_window(connection, XCB_COPY_FROM_PARENT, owner, root, 0, 0, 1, 1, 0,
                    XCB_WINDOW_CLASS_INPUT_ONLY, XCB_COPY_FROM_PARENT, 0, NULL);
  wm->selections = xselections_start(wm->server, connection, root, owner);
  xcb_set_selection_owner(connection, owner, xwm_atom(connection, "WM_S0"), XCB_CURRENT_TIME);
  xcb_set_selection_owner(connection, owner, xwm_atom(connection, "_NET_WM_CM_S0"), XCB_CURRENT_TIME);
  wm->source = wl_event_loop_add_fd(wl_display_get_event_loop(wm->server->display),
      xcb_get_file_descriptor(connection), WL_EVENT_READABLE, dispatch, wm);
  if (wm->source) {
    // XCB can buffer X events when the Wayland side flushes a focus or
    // selection change. Drain that queue before sleeping on the fd again.
    if (wm->server->awaiting_x11) {
      const struct desktop_host *host = wm->server->desktop_input;
      if (!host->x11_display(host->context, number)) goto fail;
      wl_event_source_remove(wm->deadline);
      wm->deadline = NULL;
      wm->server->awaiting_x11 = false;
      ready(wm->server);
    }
    wl_event_source_check(wm->source);
    return dispatch(fd, 0, wm);
  }
fail:
  if (wm->server->xwayland) wl_client_destroy(wm->server->xwayland);
  return 0;
}

static void set_serial(struct wl_client *client, struct wl_resource *role, uint32_t lo, uint32_t hi) {
  struct surface *surface = wl_resource_get_user_data(role);
  if (!surface) return;
  uint64_t serial = lo | ((uint64_t)hi << 32);
  struct xwm *wm = surface->server->xwm;
  if (surface->xserial || surface->pending_xserial)
    return wl_resource_post_error(role, XWAYLAND_SURFACE_V1_ERROR_ALREADY_ASSOCIATED, "duplicate association");
  if (serial <= wm->last_serial)
    return wl_resource_post_error(role, XWAYLAND_SURFACE_V1_ERROR_INVALID_SERIAL, "invalid association serial");
  surface->pending_xserial = wm->last_serial = serial;
}

static void role_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface) surface->xrole = NULL;
}

static void get_surface(struct wl_client *client, struct wl_resource *shell, uint32_t id,
                        struct wl_resource *base) {
  static const struct xwayland_surface_v1_interface requests = {
    .destroy = destroy_request, .set_serial = set_serial};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->constructed || surface->role || surface->was_child || surface->lock_role ||
      surface->cursor_role || surface->drag_role)
    return wl_resource_post_error(shell, XWAYLAND_SHELL_V1_ERROR_ROLE, "surface already has role");
  surface->server->xwm->scale_locked = true;
  surface->constructed = surface->xwayland = true;
  surface->xrole = create_resource(client, id, &xwayland_surface_v1_interface, &requests, surface, role_gone);
}

static void bind_shell(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct xwayland_shell_v1_interface requests = {
    .destroy = destroy_request, .get_xwayland_surface = get_surface};
  struct server *server = data;
  if (client != server->xwayland) return wl_client_post_implementation_error(client, "private Xwayland shell");
  create_resource(client, id, &xwayland_shell_v1_interface, &requests, server, NULL);
}

static void disconnected(struct wl_listener *listener, void *data) {
  struct xwm *wm = wl_container_of(listener, wm, gone);
  wm->server->xwayland = NULL;
  const struct desktop_host *host = wm->server->desktop_input;
  if (wm->server->publish && host && host->x11_display) {
    if (wm->server->awaiting_x11 || !host->x11_display(host->context, NULL))
      desktop_session_failed(wm->server);
  }
  xselections_finish(wm->selections);
  wm->selections = NULL;
  wl_list_remove(&listener->link);
}

bool xwm_init(struct server *server) {
  const struct desktop_host *host = server->desktop_input;
  struct xwm *wm = calloc(1, sizeof *wm);
  if (!wm) return false;
  server->xwm = wm;
  wm->server = server;
  xwm_refresh_scale(server);
  wl_list_init(&wm->windows);
  wm->wm = wm->ready = -1;
  int sockets[3] = {host->xwayland_fd, host->wm_fd, host->ready_fd};
  if (host->start_x11) {
    enum { STARTUP_TIMEOUT_MS = 10000 };
    wm->deadline = wl_event_loop_add_timer(wl_display_get_event_loop(server->display), startup_timeout, wm);
    if (!wm->deadline || wl_event_source_timer_update(wm->deadline, STARTUP_TIMEOUT_MS) < 0 ||
        !host->start_x11(host->context, sockets)) return false;
    server->awaiting_x11 = true;
  }
  wm->wm = sockets[1];
  wm->ready = sockets[2];
  server->xwayland = wl_client_create(server->display, sockets[0]);
  if (!server->xwayland) return false;
  wm->gone.notify = disconnected;
  wl_client_add_destroy_listener(server->xwayland, &wm->gone);
  server->xwayland_shell = wl_global_create(server->display, &xwayland_shell_v1_interface, 1, server, bind_shell);
  wm->source = wl_event_loop_add_fd(wl_display_get_event_loop(server->display), wm->ready,
                                    WL_EVENT_READABLE, start, wm);
  return server->xwayland_shell && wm->source;
}

void xwm_finish(struct server *server) {
  struct xwm *wm = server->xwm;
  if (wm->source) wl_event_source_remove(wm->source);
  if (wm->deadline) wl_event_source_remove(wm->deadline);
  if (wm->ready >= 0) close(wm->ready);
  if (wm->wm >= 0) close(wm->wm);
  if (wm->connection) xcb_disconnect(wm->connection);
  struct xwindow *window, *next;
  wl_list_for_each_safe(window, next, &wm->windows, link) drop(window);
  free(wm);
  server->xwm = NULL;
}
