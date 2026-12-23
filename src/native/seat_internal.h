#pragma once
#include <wayland-client.h>
#include <wayland-server-protocol.h>
#include "seat.h"

void seat_enter(void *, struct wl_pointer *, uint32_t, struct wl_surface *, wl_fixed_t, wl_fixed_t);
void seat_leave(void *, struct wl_pointer *, uint32_t, struct wl_surface *);
