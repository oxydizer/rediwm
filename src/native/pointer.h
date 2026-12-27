#pragma once
#include "server.h"

struct wl_registry;
struct pointer_protocols {
  struct zwp_relative_pointer_manager_v1 *relative_manager;
  struct zwp_relative_pointer_v1 *relative;
  struct zwp_pointer_constraints_v1 *constraints;
  struct wp_pointer_warp_v1 *warp;
  struct wl_surface *window;
  struct wl_compositor *compositor;
  struct wl_list receivers;
  struct constraint *active;
  bool local;
};

void pointer_bind(struct seat *, struct wl_registry *, uint32_t, const char *);
bool pointer_local_init(struct seat *);
void pointer_sync(struct seat *);
bool pointer_holds_focus(const struct seat *);
void seat_pointer_lock_released(struct seat *);
void pointer_finish(struct seat *);
void pointer_relative(struct seat *, uint64_t time, double dx, double dy, double raw_x, double raw_y);
bool pointer_constrain(struct seat *, wl_fixed_t *x, wl_fixed_t *y);
