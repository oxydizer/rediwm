// Check the actual native relative-motion accumulator without a Wayland socket.
#include <assert.h>
#include <stdio.h>
#include "direct_motion.h"

static void step(struct direct_motion *motion, wl_fixed_t *x, wl_fixed_t *y,
                 double dx, double dy, bool free_motion, bool accept) {
  double next_x, next_y;
  direct_motion_begin(motion, free_motion, *x, *y, dx, dy, &next_x, &next_y);
  wl_fixed_t requested_x = wl_fixed_from_double(next_x), requested_y = wl_fixed_from_double(next_y);
  if (accept) {
    *x = requested_x;
    *y = requested_y;
  }
  direct_motion_end(motion, free_motion, next_x, next_y, requested_x, requested_y, *x, *y);
}

int main(void) {
  struct direct_motion motion = {0};
  wl_fixed_t x = 0, y = 0;
  // Four quarter-fixed-unit motions must survive integer rounding, in
  // either direction. In the old fixed-coordinate path all four vanish.
  for (int i = 0; i < 4; i++)
    step(&motion, &x, &y, 1.0 / 1024, -1.0 / 1024, true, true);
  assert(x == 1 && y == -1);
  for (int i = 0; i < 4; i++)
    step(&motion, &x, &y, -1.0 / 1024, 1.0 / 1024, true, true);
  assert(x == 0 && y == 0);

  step(&motion, &x, &y, 1.0 / 1024, 0, true, true);
  assert(motion.remainder_x > 0 && x == 0);
  // External warp: no carry from the previous location.
  x = wl_fixed_from_int(40);
  step(&motion, &x, &y, 0, 0, true, true);
  assert(x == wl_fixed_from_int(40) && motion.remainder_x == 0);

  step(&motion, &x, &y, 1.0 / 1024, 0, true, true);
  // Confinement or lock rejects a motion; no drift on unlock.
  step(&motion, &x, &y, 4, 0, false, false);
  assert(x == wl_fixed_from_int(40) && !motion.valid && motion.remainder_x == 0);
  step(&motion, &x, &y, 0, 0, true, true);
  assert(x == wl_fixed_from_int(40));

  // A changed effective coordinate (e.g. a constraint tightened between
  // events) must not store a large unreachable displacement.
  step(&motion, &x, &y, 100, 0, true, false);
  assert(motion.remainder_x == 0 && x == wl_fixed_from_int(40));
  puts("Native motion precision passed: subpixel accumulation, warp and constraint reset");
}
