#pragma once
#include <stdbool.h>
#include <wayland-util.h>

struct direct_motion {
  double remainder_x, remainder_y;
  wl_fixed_t last_x, last_y;
  bool valid;
};

void direct_motion_begin(struct direct_motion *, bool free_motion, wl_fixed_t current_x, wl_fixed_t current_y,
                         double dx, double dy, double *x, double *y);
void direct_motion_end(struct direct_motion *, bool free_motion, double x, double y,
                       wl_fixed_t requested_x, wl_fixed_t requested_y, wl_fixed_t actual_x, wl_fixed_t actual_y);
