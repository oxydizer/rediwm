#pragma once
#include "server.h"

struct wl_registry;

struct cursor {
  struct server *server;
  struct wp_cursor_shape_manager_v1 *manager;
  struct wp_cursor_shape_device_v1 *device;
  struct wl_pointer *pointer;
  struct wl_client *client;
  struct surface *image;
  struct wl_listener destroyed;
  uint64_t revision;
  uint32_t parent_serial, child_serial;
  int32_t x, y;
  uint32_t shape; /* what to draw without an image */
  bool inside, local, hidden;
};

void cursor_bind(struct cursor *cursor, struct wl_registry *registry, uint32_t name);
void cursor_pointer(struct cursor *cursor, struct wl_pointer *pointer);
void cursor_compositor_shape(struct cursor *cursor, uint32_t value);
void cursor_focus(struct cursor *cursor, struct surface *target, uint32_t serial);
void cursor_set(struct wl_client *, struct wl_resource *, uint32_t, struct wl_resource *, int32_t, int32_t);
void cursor_finish(struct cursor *cursor);
bool cursor_local_init(struct cursor *cursor);
void nested_cursor(struct cursor *cursor);
void nested_flush(struct server *server);
