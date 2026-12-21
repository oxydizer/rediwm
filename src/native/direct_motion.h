#pragma once
#include <stdbool.h>
#include <wayland-util.h>

// Keep sub-24.8 movement between physical relative events, but never
// reapply motion rejected by a constraint, an output clamp or an external warp.
struct direct_motion {
  double remainder_x, remainder_y;
  wl_fixed_t last_x, last_y;
  bool valid;
};

static inline void direct_motion_begin(struct direct_motion *motion, bool free_motion,
                                       wl_fixed_t current_x, wl_fixed_t current_y,
                                       double dx, double dy, double *x, double *y) {
  // An absolute relocation (e.g. a client warp) starts a fresh sequence.
  if (!free_motion || !motion->valid || motion->last_x != current_x || motion->last_y != current_y)
    motion->remainder_x = motion->remainder_y = 0;
  *x = wl_fixed_to_double(current_x) + dx + motion->remainder_x;
  *y = wl_fixed_to_double(current_y) + dy + motion->remainder_y;
}

static inline void direct_motion_end(struct direct_motion *motion, bool free_motion,
                                     double x, double y, wl_fixed_t requested_x, wl_fixed_t requested_y,
                                     wl_fixed_t actual_x, wl_fixed_t actual_y) {
  motion->valid = free_motion;
  motion->last_x = actual_x;
  motion->last_y = actual_y;
  // x and y have already been clamped to a connected output. Carry only
  // the fixed-point rounding error, not an unreachable displacement.
  motion->remainder_x = free_motion && actual_x == requested_x ? x - wl_fixed_to_double(actual_x) : 0;
  motion->remainder_y = free_motion && actual_y == requested_y ? y - wl_fixed_to_double(actual_y) : 0;
}
