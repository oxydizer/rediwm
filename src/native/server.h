#pragma once
#include "../surface_layout.h"
#include <stdbool.h>
#include <wayland-server-core.h>

enum { WIDTH = 320, HEIGHT = 240, MAX_SIDE = 4096 };
struct server {
  struct wl_display *display;
  struct wl_list surfaces, output_bindings;
  pixman_image_t *output;
  const char *socket;
  char path[128], temporary[128];
  int failed;
  struct nested *nested;
  struct seat *seat;
  void (*sync_focus)(struct seat *);
  bool (*publish)(struct server *);
};

void output_resized(struct server *server);
void ready(struct server *server);
void repaint(struct server *server);
int run_server(const char *socket, struct nested *nested,
               bool (*start)(struct server *), void (*finish)(struct nested *));

struct surface {
  struct server *server;
  struct wl_list link, frames;
  struct wl_resource *base, *shell, *role, *top, *pending;
  struct wl_listener buffer_destroy;
  bool attached, constructed, on_output;
  enum { INITIAL, CONFIGURED, ACKED } phase;
  struct wl_array serials;
  int32_t dx, dy;
  int64_t x, y;
  pixman_image_t *image;
  int width, height; // Logical extents shared by drawing and picking.
  int32_t pending_scale, pending_transform;
  struct wl_resource *viewport;
  struct surface_layout view;
  bool geometry_dirty;
  pixman_region32_t input, pending_input;
  bool limited, pending_limited;
};

bool init_viewporter(struct server *server);
bool apply_geometry(struct surface *surface);
