#pragma once
#include <wayland-client.h>
void observe_input(struct wl_registry *registry, uint32_t global, uint32_t version);
struct wl_output *observe_output(struct wl_registry *registry, uint32_t global, uint32_t version);
void observe_membership(struct wl_surface *surface, struct wl_output *output);
