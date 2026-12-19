#pragma once
#include <stdbool.h>
#include <wayland-client.h>
struct window_observer {
  struct wl_surface *surface;
  struct wl_seat *seat;
  struct xdg_toplevel *top;
  struct wp_viewport *viewport;
  bool commit, maximized;
};
void observe_input(struct wl_registry *registry, uint32_t global, uint32_t version, struct window_observer *window);
struct wl_output *observe_output(struct wl_registry *registry, uint32_t global, uint32_t version);
void observe_membership(struct wl_surface *surface, struct wl_output *output);
