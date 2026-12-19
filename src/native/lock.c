// Native client locks retain an opaque guard even if the client goes
// away. Normal scene leaves are excluded before either renderer runs.
#include <stdlib.h>
#include <string.h>
#include "server.h"
#include "desktop.h"
#include "session-lock-server.h"

uint64_t lock_ticket(struct server *server) {
  struct lock *lock = server->locker;
  return lock && !lock->covered ? lock->epoch : 0;
}

void lock_presented(struct server *server, uint64_t epoch) {
  if (!epoch || epoch != lock_ticket(server)) return;
  server->locker->covered = true;
  if (server->locker->client) ext_session_lock_v1_send_locked(server->locker->client);
  const struct desktop_host *host = server->desktop_input;
  if (host && host->lock_covered) host->lock_covered(host->context);
}

static void configure(struct surface *surface) {
  struct window_configure *entry = wl_array_add(&surface->serials, sizeof *entry);
  if (!entry) return wl_resource_post_no_memory(surface->lock_surface);
  *entry = (struct window_configure){.serial = wl_display_next_serial(surface->server->display),
                                     .box = surface->lock_head->box};
  ext_session_lock_surface_v1_send_configure(surface->lock_surface, entry->serial,
                                              entry->box.width, entry->box.height);
}

void lock_resize(struct server *server) {
  if (!server->locker) return;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->lock_head) configure(surface);
}

static void ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  if (!window_take_configure(surface, serial))
    wl_resource_post_error(resource, EXT_SESSION_LOCK_SURFACE_V1_ERROR_INVALID_SERIAL, "invalid configure");
}

bool lock_validate(struct surface *surface, const struct update *update) {
  struct wl_resource *role = surface->lock_surface;
  if (!role) return true;
  if (surface->phase != ACKED) {
    wl_resource_post_error(role, EXT_SESSION_LOCK_SURFACE_V1_ERROR_COMMIT_BEFORE_FIRST_ACK, "configure not acknowledged");
    return false;
  }
  if (!update->image) {
    wl_resource_post_error(role, EXT_SESSION_LOCK_SURFACE_V1_ERROR_NULL_BUFFER, "lock surface needs a buffer");
    return false;
  }
  struct rediwm_snap box = surface->lock_size;
  if (update->window.ack.serial) box = update->window.ack.box;
  if (box.width != update->width || box.height != update->height) {
    wl_resource_post_error(role, EXT_SESSION_LOCK_SURFACE_V1_ERROR_DIMENSIONS_MISMATCH, "incorrect lock surface size");
    return false;
  }
  surface->lock_size = box;
  return true;
}

void lock_forget(struct surface *surface) {
  if (!surface->lock_surface) return;
  wl_resource_set_user_data(surface->lock_surface, NULL);
  surface->lock_surface = NULL;
  surface->lock_head = NULL;
  rediwm_node_set_enabled(&surface->tree->node, false);
}

void lock_output_gone(struct output_head *head) {
  struct surface *surface;
  wl_list_for_each(surface, &head->server->surfaces, link)
    if (surface->lock_head == head) lock_forget(surface);
}

static void surface_gone(struct wl_resource *role) {
  struct surface *surface = wl_resource_get_user_data(role);
  if (!surface) return;
  lock_forget(surface);
  repaint(surface->server);
}

static void get_surface(struct wl_client *client, struct wl_resource *resource, uint32_t id,
                        struct wl_resource *base, struct wl_resource *output) {
  static const struct ext_session_lock_surface_v1_interface requests = {
    .destroy = destroy_request, .ack_configure = ack};
  struct server *server = wl_resource_get_user_data(resource);
  struct output_head *head = wl_resource_get_user_data(output);
  if (!server || !head) {
    create_resource(client, id, &ext_session_lock_surface_v1_interface, &requests, NULL, NULL);
    return;
  }
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->role || surface->constructed || surface->was_child || surface->lock_role ||
      surface->cursor_role || surface->drag_role)
    return wl_resource_post_error(resource, EXT_SESSION_LOCK_V1_ERROR_ROLE, "surface already has a role");
  if (surface->committed || surface->attached)
    return wl_resource_post_error(resource, EXT_SESSION_LOCK_V1_ERROR_ALREADY_CONSTRUCTED, "surface already used");
  struct surface *other;
  wl_list_for_each(other, &server->surfaces, link)
    if (other->lock_head == head)
      return wl_resource_post_error(resource, EXT_SESSION_LOCK_V1_ERROR_DUPLICATE_OUTPUT, "duplicate lock surface");
  surface->lock_surface = create_resource(client, id, &ext_session_lock_surface_v1_interface,
                                           &requests, surface, surface_gone);
  if (!surface->lock_surface) return;
  surface->lock_role = true;
  surface->lock_head = head;
  configure(surface);
}

static void detach(struct server *server) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) lock_forget(surface);
  server->locker->client = NULL;
}

static void abandoned(struct wl_resource *resource) {
  struct server *server = wl_resource_get_user_data(resource);
  if (!server || !server->locker || server->locker->client != resource) return;
  detach(server);
  if (!server->publish) return;
  server->reset_input(server->seat);
  repaint(server);
}

static void destroy_lock(struct wl_client *client, struct wl_resource *resource) {
  struct server *server = wl_resource_get_user_data(resource);
  if (server && server->locker->covered)
    return wl_resource_post_error(resource, EXT_SESSION_LOCK_V1_ERROR_INVALID_DESTROY, "unlock required");
  wl_resource_destroy(resource);
}

static void release(struct server *server) {
  server->reset_input(server->seat);
  server->pending_focus = server->locker->restore_id;
  server->locker = NULL;
  server->desktop_input->announce_lock(server->desktop_input->context, false);
  desktop_windows_changed(server);
  repaint(server);
}

void desktop_guard_authenticated(void *data) {
  struct server *server = data;
  if (server->locker && server->locker->origin == LOCK_BUILTIN && !server->locker->client)
    release(server);
}

static void unlock(struct wl_client *client, struct wl_resource *resource) {
  struct server *server = wl_resource_get_user_data(resource);
  if (!server || !server->locker || server->locker->client != resource || !server->locker->covered)
    return wl_resource_post_error(resource, EXT_SESSION_LOCK_V1_ERROR_INVALID_UNLOCK, "lock not confirmed");
  detach(server);
  wl_resource_destroy(resource);
  release(server);
}

static void engage(struct server *server, enum lock_origin origin) {
  // Report before any scene, input or worker changes. No allocation
  // determines whether the desktop is protected.
  server->desktop_input->announce_lock(server->desktop_input->context, true);
  server->locker = &server->guard;
  desktop_stop_capture(server);
  server->guard = (struct lock){.origin = origin, .restore_id = server->focused_window,
                               .epoch = ++server->lock_epoch};
  server->reset_input(server->seat);
  desktop_windows_changed(server);
}

bool lock_key(struct server *server, uint32_t code, bool pressed) {
  struct lock *guard = server->locker;
  if (!guard || guard->client) return false;
  const struct desktop_host *host = server->desktop_input;
  if (!pressed || !host || !host->guard_key) return true;
  if (guard->origin == LOCK_CLIENT) {
    // A key after client death requests local recovery. Once local input
    // begins no replacement client may see further keystrokes.
    guard->origin = LOCK_BUILTIN;
    repaint(server);
  } else if (server->guard_view) host->guard_key(host->context, code);
  return true;
}

void lock_local(struct server *server) {
  if (server->locker || !server->desktop_input || !server->desktop_input->guard_key) return;
  engage(server, LOCK_BUILTIN);
  repaint(server);
}

bool desktop_lock_pending(void *data) {
  struct server *server = data;
  lock_local(server);
  if (!server->head_count) lock_presented(server, lock_ticket(server));
  return lock_ticket(server) != 0;
}

void desktop_request_cover(void *data) {
  repaint(data);
}

static void request_lock(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct ext_session_lock_v1_interface requests = {
    .destroy = destroy_lock, .get_lock_surface = get_surface, .unlock_and_destroy = unlock};
  struct server *server = wl_resource_get_user_data(manager);
  bool accept = !server->locker || (server->locker->origin == LOCK_CLIENT && !server->locker->client);
  struct wl_resource *resource = create_resource(client, id, &ext_session_lock_v1_interface,
      &requests, accept ? server : NULL, abandoned);
  if (!resource) return;
  if (!accept) return ext_session_lock_v1_send_finished(resource);
  if (!server->locker) engage(server, LOCK_CLIENT);
  server->locker->client = resource;
  server->locker->covered = false;
  server->locker->epoch = ++server->lock_epoch;
  repaint(server);
  if (!server->head_count) lock_presented(server, lock_ticket(server));
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_session_lock_manager_v1_interface requests = {
    .destroy = destroy_request, .lock = request_lock};
  create_resource(client, id, &ext_session_lock_manager_v1_interface, &requests, data, NULL);
}

bool lock_init(struct server *server) {
  if (server->desktop_input->startup_locked) engage(server, LOCK_BUILTIN);
  if (!server->presentation_available) return true;
  return wl_global_create(server->display, &ext_session_lock_manager_v1_interface, 1, server, bind_manager) != NULL;
}
