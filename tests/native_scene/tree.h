#pragma once
#include <wayland-client.h>

void exercise_tree(struct wl_display *display, struct wl_compositor *compositor,
                   struct wl_subcompositor *manager, struct wl_surface *root,
                   struct wl_shm_pool *pool, int stride);
