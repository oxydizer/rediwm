#pragma once
#include <stdint.h>
struct window_menu_box { int32_t x, y, width, height; };
struct window_menu {
  uint64_t target_id, layout_revision;
  struct window_menu_box box;
  uint32_t actions[3], count;
  int32_t selected, pressed;
};
