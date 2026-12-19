#pragma once
#include <stdint.h>
#include <stdbool.h>
#include "../scene_graph.h"

struct surface;
struct update;

struct size_limits {
  int32_t min_width, min_height, max_width, max_height;
};

struct window_configure {
  uint32_t serial, edges, state;
  struct rediwm_snap box;
};

struct window_state {
  struct rediwm_snap geometry;
  struct size_limits limits;
  struct window_configure ack;
};

bool window_fullscreen(const struct surface *surface);
void window_configure(struct surface *surface);
void window_ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial);
void window_geometry(struct wl_client *client, struct wl_resource *resource,
                     int32_t x, int32_t y, int32_t width, int32_t height);
void window_apply(struct surface *surface, struct update *update);
struct rediwm_snap window_bounds(struct surface *surface);
void window_resize(struct surface *surface, struct rediwm_snap box, uint32_t edges, bool active);
extern const struct xdg_toplevel_interface window_requests;
