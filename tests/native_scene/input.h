#pragma once
#include <wayland-client.h>
void observe_input(struct wl_registry *registry, uint32_t global, uint32_t version);
