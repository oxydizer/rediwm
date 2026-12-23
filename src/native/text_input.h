#pragma once
#include <wayland-server-core.h>
#include <stdbool.h>

struct seat;
struct wl_registry;
struct text_relay {
  struct zwp_text_input_manager_v3 *manager;
  struct wl_list inputs;
  struct text_input *active;
  uint64_t order;
  // The nested relay keeps its parent manager. The direct path owns an IME.
  bool direct;
  void *method;
  uint64_t shell_token;
  bool (*key_event)(struct seat *, uint32_t time, uint32_t code, uint32_t state);
  bool (*modifiers_event)(struct seat *);
  void (*keymap_event)(struct seat *);
  void (*repeat_event)(struct seat *);
};

bool text_init_direct(struct seat *);
void text_bind_parent(struct seat *, struct wl_registry *, uint32_t);
void text_sync(struct seat *);
void text_finish(struct seat *);
