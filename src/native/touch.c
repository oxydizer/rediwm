// Each wl_touch resource owns just the sequences it observed from down.
// A finger stays with that surface across motion, even outside its bounds.
#include <stdlib.h>
#include <wayland-client.h>
#include <wayland-server-protocol.h>
#include "seat.h"
#include "desktop.h"

struct device {
  struct wl_list link, points;
  struct wl_resource *resource;
  bool pending;
};

struct point {
  struct wl_list link;
  struct device *device;
  struct surface *surface;
  struct wl_listener destroyed;
  int32_t id;
};

static struct point *find(struct device *device, int32_t id) {
  struct point *point;
  wl_list_for_each(point, &device->points, link)
    if (point->id == id) return point;
  return NULL;
}

static void drop(struct point *point) {
  wl_list_remove(&point->link);
  wl_list_remove(&point->destroyed.link);
  free(point);
}

static void clear(struct device *device, bool cancel) {
  if (cancel && !wl_list_empty(&device->points)) wl_touch_send_cancel(device->resource);
  struct point *point, *next;
  wl_list_for_each_safe(point, next, &device->points, link) drop(point);
  device->pending = false;
}

static void destroyed(struct wl_listener *listener, void *data) {
  struct point *point = wl_container_of(listener, point, destroyed);
  clear(point->device, true);
}

void touch_sync(struct touch *touch) {
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    struct point *point;
    wl_list_for_each(point, &device->points, link) {
      if (point->surface->root) continue;
      clear(device, true);
      break;
    }
  }
}

// One contact emulates a primary button for shell controls and clients
// without wl_touch. A physical pointer event ends the emulated grab.
enum { PRIMARY_BUTTON = 0x110 };

static void emulate(struct touch *touch, uint32_t time, int32_t id, wl_fixed_t x, wl_fixed_t y) {
  struct seat *seat = touch->server->seat;
  if (touch->emulating || seat->buttons) return;
  touch->emulating = true;
  touch->pointer_id = id;
  touch->time = time;
  touch->pointer_inside = seat->inside;
  touch->pointer_x = seat->x;
  touch->pointer_y = seat->y;
  seat->inside = true;
  seat->cursor.inside = false;
  seat_motion(seat, NULL, time, x, y);
  seat_button(seat, NULL, 0, time, PRIMARY_BUTTON, WL_POINTER_BUTTON_STATE_PRESSED);
}

static void release_pointer(struct touch *touch, uint32_t time) {
  struct seat *seat = touch->server->seat;
  touch->emulating = false;
  if (!touch->server->publish) return;
  seat_button(seat, NULL, 0, time, PRIMARY_BUTTON, WL_POINTER_BUTTON_STATE_RELEASED);
  seat->inside = seat->cursor.inside = touch->pointer_inside;
  seat_motion(seat, NULL, time, touch->pointer_x, touch->pointer_y);
}

void touch_interrupt(struct touch *touch) {
  if (!touch->emulating) return;
  if (touch->server->publish) {
    desktop_panel_motion(touch->server, 0, 0, false);
    desktop_motion(touch->server, 0, 0, false);
  }
  release_pointer(touch, touch->time);
}

static bool accepts_touch(struct touch *touch, struct surface *target) {
  if (!target) return false;
  const struct desktop_host *host = touch->server->desktop_input;
  if (host && host->menu_open(host->context)) return false;
  struct device *device;
  wl_list_for_each(device, &touch->devices, link)
    if (wl_resource_get_client(device->resource) == wl_resource_get_client(target->base)) return true;
  return false;
}

static void down(void *data, struct wl_touch *parent, uint32_t parent_serial, uint32_t time,
                 struct wl_surface *window, int32_t id, wl_fixed_t x, wl_fixed_t y) {
  struct touch *touch = data;
  idle_activity(touch->server->seat);
  struct server *server = touch->server;
  wl_fixed_t sx, sy;
  struct surface *target = surface_at(server, x, y, &sx, &sy);
  if (!accepts_touch(touch, target)) return emulate(touch, time, id, x, y);
  if (!seat_touch_focus(server->seat, target)) return;
  uint32_t serial = wl_display_next_serial(server->display);
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    if (wl_resource_get_client(device->resource) != wl_resource_get_client(target->base)) continue;
    struct point *point = calloc(1, sizeof *point);
    if (!point) return wl_resource_post_no_memory(device->resource);
    point->device = device;
    point->surface = target;
    point->id = id;
    point->destroyed.notify = destroyed;
    wl_resource_add_destroy_listener(target->base, &point->destroyed);
    wl_list_insert(&device->points, &point->link);
    remember_input(server->seat, device->resource, serial);
    wl_touch_send_down(device->resource, serial, time, target->base, id, sx, sy);
    device->pending = true;
  }
}

static void motion(void *data, struct wl_touch *parent, uint32_t time, int32_t id,
                   wl_fixed_t x, wl_fixed_t y) {
  struct touch *touch = data;
  idle_activity(touch->server->seat);
  if (touch->emulating && touch->pointer_id == id) {
    touch->time = time;
    return seat_motion(touch->server->seat, NULL, time, x, y);
  }
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    struct point *point = find(device, id);
    if (!point) continue;
    wl_fixed_t sx, sy;
    if (!surface_local(point->surface, x, y, true, &sx, &sy)) {
      clear(device, true);
      continue;
    }
    wl_touch_send_motion(device->resource, time, id, sx, sy);
    device->pending = true;
  }
}

static void up(void *data, struct wl_touch *parent, uint32_t parent_serial, uint32_t time, int32_t id) {
  struct touch *touch = data;
  idle_activity(touch->server->seat);
  if (touch->emulating && touch->pointer_id == id) return release_pointer(touch, time);
  uint32_t serial = wl_display_next_serial(touch->server->display);
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    struct point *point = find(device, id);
    if (!point) continue;
    remember_input(touch->server->seat, device->resource, serial);
    wl_touch_send_up(device->resource, serial, time, id);
    device->pending = true;
    drop(point);
  }
}

static void frame(void *data, struct wl_touch *parent) {
  struct touch *touch = data;
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    if (device->pending) wl_touch_send_frame(device->resource);
    device->pending = false;
  }
}

static void cancel(void *data, struct wl_touch *parent) {
  struct touch *touch = data;
  touch_interrupt(touch);
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) clear(device, true);
}

static void shape(void *data, struct wl_touch *parent, int32_t id, wl_fixed_t major, wl_fixed_t minor) {
  struct touch *touch = data;
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    if (wl_resource_get_version(device->resource) < WL_TOUCH_SHAPE_SINCE_VERSION || !find(device, id)) continue;
    wl_touch_send_shape(device->resource, id, major, minor);
    device->pending = true;
  }
}

static void orientation(void *data, struct wl_touch *parent, int32_t id, wl_fixed_t angle) {
  struct touch *touch = data;
  struct device *device;
  wl_list_for_each(device, &touch->devices, link) {
    if (wl_resource_get_version(device->resource) < WL_TOUCH_ORIENTATION_SINCE_VERSION || !find(device, id)) continue;
    wl_touch_send_orientation(device->resource, id, angle);
    device->pending = true;
  }
}

const struct wl_touch_listener seat_touch_events = {
    .down = down, .up = up, .motion = motion, .frame = frame, .cancel = cancel,
    .shape = shape, .orientation = orientation};

void touch_capability(struct touch *touch, struct wl_seat *parent, bool present) {
  if (present && !touch->parent) {
    touch->parent = wl_seat_get_touch(parent);
    if (touch->parent) wl_touch_add_listener(touch->parent, &seat_touch_events, touch);
  } else if (!present && touch->parent) {
    cancel(touch, touch->parent);
    if (wl_touch_get_version(touch->parent) >= WL_TOUCH_RELEASE_SINCE_VERSION)
      wl_touch_release(touch->parent);
    else wl_touch_destroy(touch->parent);
    touch->parent = NULL;
  }
}

static void gone(struct wl_resource *resource) {
  struct device *device = wl_resource_get_user_data(resource);
  clear(device, false);
  wl_list_remove(&device->link);
  free(device);
}

void touch_bind(struct touch *touch, struct wl_client *client, struct wl_resource *binding, uint32_t id) {
  static const struct wl_touch_interface requests = {.release = destroy_request};
  struct device *device = calloc(1, sizeof *device);
  if (!device) return wl_client_post_no_memory(client);
  device->resource = create_version(client, id, wl_resource_get_version(binding), &wl_touch_interface,
                                    &requests, device, gone);
  if (!device->resource) return free(device);
  wl_list_init(&device->points);
  wl_list_insert(&touch->devices, &device->link);
}
