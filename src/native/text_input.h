#pragma once
#include <wayland-server-core.h>

struct seat;
struct wl_registry;
struct text_relay {
  struct zwp_text_input_manager_v3 *manager;
  struct wl_list inputs;
  struct text_input *active;
  uint64_t order;
};

void text_bind_parent(struct seat *, struct wl_registry *, uint32_t);
void text_sync(struct seat *);
void text_finish(struct seat *);
