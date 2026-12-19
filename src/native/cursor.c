// The child can select a shape or an image only for its own pointer focus.
// The corresponding parent request always uses the parent's enter serial.
#include <stdlib.h>
#include <wayland-client.h>
#include "seat.h"
#include "cursor-shape-server.h"
#include "cursor-shape-client.h"

static void detach(struct cursor *cursor) {
  if (!cursor->image) return;
  cursor->image->cursor_commit = NULL;
  wl_list_remove(&cursor->destroyed.link);
  cursor->image = NULL;
}

static void shape(struct cursor *cursor, uint32_t value) {
  detach(cursor);
  cursor->hidden = false;
  if (!cursor->inside || !cursor->device || !cursor->server->publish) return;
  wp_cursor_shape_device_v1_set_shape(cursor->device, cursor->parent_serial, value);
  nested_flush(cursor->server);
}

void cursor_focus(struct cursor *cursor, struct surface *target, uint32_t serial) {
  cursor->client = target ? wl_resource_get_client(target->base) : NULL;
  cursor->child_serial = serial;
  shape(cursor, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
}

static void destroyed(struct wl_listener *listener, void *data) {
  struct cursor *cursor = wl_container_of(listener, cursor, destroyed);
  shape(cursor, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
  if (cursor->local) repaint(cursor->server);
}

static void committed(struct surface *surface, int32_t dx, int32_t dy) {
  struct cursor *cursor = &surface->server->seat->cursor;
  cursor->revision++;
  cursor->x = rediwm_node_coordinate((int64_t)cursor->x - dx);
  cursor->y = rediwm_node_coordinate((int64_t)cursor->y - dy);
  if (cursor->local) repaint(cursor->server);
  else nested_cursor(cursor);
}

static bool authorized(struct cursor *cursor, struct wl_client *client, uint32_t serial) {
  return (cursor->pointer || cursor->local) && cursor->inside && client == cursor->client && serial == cursor->child_serial;
}

void cursor_set(struct wl_client *client, struct wl_resource *pointer, uint32_t serial,
                struct wl_resource *resource, int32_t x, int32_t y) {
  struct seat *seat = wl_resource_get_user_data(pointer);
  struct cursor *cursor = &seat->cursor;
  if (!authorized(cursor, client, serial)) return;
  struct surface *surface = resource ? wl_resource_get_user_data(resource) : NULL;
  if (surface && (surface->role || surface->lock_role || surface->drag_role || surface->constructed || surface->was_child))
    return wl_resource_post_error(pointer, WL_POINTER_ERROR_ROLE, "surface already has a role");
  detach(cursor);
  cursor->revision++;
  cursor->hidden = !surface;
  cursor->x = x;
  cursor->y = y;
  if (surface) {
    surface->cursor_role = true;
    surface->cursor_commit = committed;
    cursor->image = surface;
    cursor->destroyed.notify = destroyed;
    wl_resource_add_destroy_listener(resource, &cursor->destroyed);
    schedule_callbacks(surface->server);
  }
  if (cursor->local) repaint(cursor->server);
  else nested_cursor(cursor);
}

struct shape_device {
  struct cursor *cursor;
  struct wl_listener pointer_destroyed;
};

static void pointer_destroyed(struct wl_listener *listener, void *data) {
  struct shape_device *device = wl_container_of(listener, device, pointer_destroyed);
  wl_list_remove(&listener->link);
  device->cursor = NULL;
}

static void device_gone(struct wl_resource *resource) {
  struct shape_device *device = wl_resource_get_user_data(resource);
  if (device->cursor) wl_list_remove(&device->pointer_destroyed.link);
  free(device);
}

static void set_shape(struct wl_client *client, struct wl_resource *resource, uint32_t serial, uint32_t value) {
  struct shape_device *device = wl_resource_get_user_data(resource);
  if (!device->cursor || !authorized(device->cursor, client, serial)) return;
  if (value < WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT || value > WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_ZOOM_OUT)
    return wl_resource_post_error(resource, WP_CURSOR_SHAPE_DEVICE_V1_ERROR_INVALID_SHAPE, "invalid shape");
  shape(device->cursor, value);
  if (device->cursor->local) repaint(device->cursor->server);
}

static void get_pointer(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                        struct wl_resource *pointer) {
  static const struct wp_cursor_shape_device_v1_interface requests = {
      .destroy = destroy_request, .set_shape = set_shape};
  struct shape_device *device = calloc(1, sizeof *device);
  if (!device) return wl_client_post_no_memory(client);
  if (!create_resource(client, id, &wp_cursor_shape_device_v1_interface, &requests, device, device_gone))
    return free(device);
  device->cursor = wl_resource_get_user_data(manager);
  device->pointer_destroyed.notify = pointer_destroyed;
  wl_resource_add_destroy_listener(pointer, &device->pointer_destroyed);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  // No tablet global exists on this seat.
  static const struct wp_cursor_shape_manager_v1_interface requests = {
      .destroy = destroy_request, .get_pointer = get_pointer};
  create_resource(client, id, &wp_cursor_shape_manager_v1_interface, &requests, data, NULL);
}

void cursor_pointer(struct cursor *cursor, struct wl_pointer *pointer) {
  if (cursor->device) wp_cursor_shape_device_v1_destroy(cursor->device);
  cursor->pointer = pointer;
  cursor->device = pointer && cursor->manager ? wp_cursor_shape_manager_v1_get_pointer(cursor->manager, pointer) : NULL;
}

void cursor_bind(struct cursor *cursor, struct wl_registry *registry, uint32_t name) {
  if (cursor->manager) return;
  cursor->manager = wl_registry_bind(registry, name, &wp_cursor_shape_manager_v1_interface, 1);
  if (!cursor->manager) return;
  cursor_pointer(cursor, cursor->pointer);
  if (!wl_global_create(cursor->server->display, &wp_cursor_shape_manager_v1_interface, 1, cursor, bind_manager)) {
    cursor->server->failed = 1;
    wl_display_terminate(cursor->server->display);
  }
}

void cursor_finish(struct cursor *cursor) {
  detach(cursor);
  cursor_pointer(cursor, NULL);
  if (cursor->manager) wp_cursor_shape_manager_v1_destroy(cursor->manager);
}
