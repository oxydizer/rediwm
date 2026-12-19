#pragma once
#include <wayland-server-core.h>
#include "../scene_graph.h"

struct server;
struct surface;
struct scene_view;

enum { MAX_HEADS = 16 };
struct output_mode {
  int width, height, refresh_mhz;
  int physical_width, physical_height;
  uint32_t identity;
  char name[48];
};

struct output_head {
  struct server *server;
  struct wl_global *global;
  struct wl_list color_outputs;
  unsigned index;
  struct rediwm_snap box, usable;
  struct output_mode mode;
};

bool output_layout(struct server *, const struct output_mode *modes, unsigned count);
void output_resized(struct server *);
void output_membership(struct scene_view *, uint32_t mask);
uint32_t output_intersections(struct server *, struct scene_view *);
struct rediwm_snap output_area(struct surface *, bool whole);
void output_clamp(struct server *, double *x, double *y);
