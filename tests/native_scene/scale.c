// Exercise the same preference rule as the fractional-scale protocol.
#include <assert.h>
#include <stdio.h>
#include <pixman.h>
#include <wayland-server-protocol.h>
#include "output.h"

int main(void) {
  struct output_head heads[] = {
      {.index = 0, .mode.scale = 120},
      {.index = 1, .mode.scale = 192},
  };
  assert(output_preferred_scale(heads, 2, 0, NULL) == 120);
  assert(output_preferred_scale(heads, 2, 0, &heads[1]) == 192);
  // Geometry is authoritative for mapped surfaces, including those whose
  // render draw is culled by an opaque child or another window.
  assert(output_preferred_scale(heads, 2, 1, &heads[1]) == 120);
  assert(output_preferred_scale(heads, 2, 2, &heads[0]) == 192);
  assert(output_preferred_scale(heads, 2, 3, NULL) == 192);
  // A disappearing secondary output restores the primary's density.
  assert(output_preferred_scale(heads, 1, 0, &heads[1]) == 120);
  assert(output_preferred_scale(heads, 0, 0, NULL) == 120);
  heads[0].mode.scale = 96;
  assert(output_preferred_scale(heads, 2, 1, NULL) == 120);
  assert(output_preferred_scale(heads, 2, 4, NULL) == 120);
  puts("Native scale passed: initial fullscreen, geometry and output removal");
}
