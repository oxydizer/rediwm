#pragma once
#include <wayland-client.h>
#include <wayland-server-protocol.h>
#include "seat.h"

static inline bool owns(struct wl_resource *device, struct surface *target) {
  return target && target->base && wl_resource_get_client(device) == wl_resource_get_client(target->base);
}

static inline void frame(struct wl_resource *resource) {
  if (wl_resource_get_version(resource) >= WL_POINTER_FRAME_SINCE_VERSION)
    wl_pointer_send_frame(resource);
}

void seat_enter(void *, struct wl_pointer *, uint32_t, struct wl_surface *, wl_fixed_t, wl_fixed_t);
void seat_leave(void *, struct wl_pointer *, uint32_t, struct wl_surface *);
