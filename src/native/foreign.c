// Read-only ext-foreign-toplevel-list. A handle follows one mapping, not
// the wl_surface resource that a client can unmap and reuse.
#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "server.h"
#include "ext-foreign-list-server.h"

struct subscription {
  struct wl_resource *resource;
  struct wl_list link;
  uint64_t seen;
  bool stopped;
};

struct handle {
  struct wl_resource *resource;
  struct wl_list link;
  uint64_t id;
  char *title, *app;
};

uint64_t foreign_handle_id(struct wl_resource *resource) {
  struct handle *handle = wl_resource_get_user_data(resource);
  return handle ? handle->id : 0;
}

static void handle_gone(struct wl_resource *resource) {
  struct handle *handle = wl_resource_get_user_data(resource);
  if (!handle) return;
  wl_list_remove(&handle->link);
  free(handle->title);
  free(handle->app);
  free(handle);
}

static bool changed(struct wl_resource *resource, char **previous, const char *value) {
  if (!value) value = "";
  if (*previous && !strcmp(*previous, value)) return false;
  char *copy = strdup(value);
  if (!copy) {
    wl_resource_post_no_memory(resource);
    return false;
  }
  free(*previous);
  *previous = copy;
  return true;
}

static void update(struct handle *handle, struct surface *surface) {
  struct wl_resource *resource = handle->resource;
  bool title = changed(resource, &handle->title, surface->title);
  bool app = changed(resource, &handle->app, surface->app_id);
  if (title) ext_foreign_toplevel_handle_v1_send_title(resource, handle->title);
  if (app) ext_foreign_toplevel_handle_v1_send_app_id(resource, handle->app);
  if (title || app) ext_foreign_toplevel_handle_v1_send_done(resource);
}

static void announce(struct server *server, struct subscription *subscription) {
  if (server->locker) return;
  static const struct ext_foreign_toplevel_handle_v1_interface requests = {.destroy = destroy_request};
  struct wl_client *client = wl_resource_get_client(subscription->resource);
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!is_window(surface) || !surface->base || surface->map_id <= subscription->seen) continue;
    struct handle *handle = calloc(1, sizeof *handle);
    if (!handle) return wl_client_post_no_memory(client);
    handle->id = surface->map_id;
    handle->resource = create_resource(client, 0, &ext_foreign_toplevel_handle_v1_interface, &requests, handle, handle_gone);
    if (!handle->resource) return free(handle);
    wl_list_insert(&server->handles, &handle->link);
    char identifier[33];
    snprintf(identifier, sizeof identifier, "%016" PRIx64 "%016" PRIx64, server->generation, handle->id);
    ext_foreign_toplevel_list_v1_send_toplevel(subscription->resource, handle->resource);
    ext_foreign_toplevel_handle_v1_send_identifier(handle->resource, identifier);
    update(handle, surface);
  }
  subscription->seen = server->newest_window;
}

void foreign_sync(struct server *server) {
  if (server->locker) return;
  struct handle *handle, *next;
  wl_list_for_each_safe(handle, next, &server->handles, link) {
    struct surface *surface;
    bool mapped = false;
    wl_list_for_each(surface, &server->surfaces, link) {
      if (surface->map_id != handle->id || !is_window(surface) || !surface->base) continue;
      update(handle, surface);
      mapped = true;
      break;
    }
    if (mapped) continue;
    struct wl_resource *resource = handle->resource;
    ext_foreign_toplevel_handle_v1_send_closed(resource);
    handle_gone(resource);
    wl_resource_set_user_data(resource, NULL);
  }
  struct subscription *subscription;
  wl_list_for_each(subscription, &server->subscriptions, link)
    if (!subscription->stopped && subscription->seen != server->newest_window) announce(server, subscription);
}

static void stop(struct wl_client *client, struct wl_resource *resource) {
  struct subscription *subscription = wl_resource_get_user_data(resource);
  if (subscription->stopped) return;
  subscription->stopped = true;
  ext_foreign_toplevel_list_v1_send_finished(resource);
}

static void list_gone(struct wl_resource *resource) {
  struct subscription *subscription = wl_resource_get_user_data(resource);
  wl_list_remove(&subscription->link);
  free(subscription);
}

static void bind_list(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_foreign_toplevel_list_v1_interface requests = {.stop = stop, .destroy = destroy_request};
  struct server *server = data;
  struct subscription *subscription = calloc(1, sizeof *subscription);
  if (!subscription) return wl_client_post_no_memory(client);
  subscription->resource = create_resource(client, id, &ext_foreign_toplevel_list_v1_interface,
                                            &requests, subscription, list_gone);
  if (!subscription->resource) return free(subscription);
  wl_list_insert(&server->subscriptions, &subscription->link);
  announce(server, subscription);
}

extern uint64_t frame_time_ns(void);

bool foreign_init(struct server *server) {
  server->generation = frame_time_ns();
  wl_list_init(&server->subscriptions);
  wl_list_init(&server->handles);
  return wl_global_create(server->display, &ext_foreign_toplevel_list_v1_interface, 1, server, bind_list) != NULL;
}
