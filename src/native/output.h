#pragma once
#include <wayland-server-core.h>
#include "../scene_graph.h"

struct server;
struct surface;
struct scene_view;

enum { MAX_HEADS = 16, SCALE_UNIT = 120 };
struct output_mode {
  int width, height, refresh_mhz;
  int physical_width, physical_height;
  int x, y;
  bool positioned;
  uint32_t identity, scale;
  enum wl_output_transform transform;
  char name[48];
};

struct output_head {
  struct server *server;
  struct wl_global *global;
  struct wl_list color_outputs, logical_outputs;
  unsigned index;
  struct rediwm_snap box, usable, pixels;
  struct output_mode mode;
  float hdr_white;
  uint16_t hdr_peak;
  uint64_t color_id;
};

// Geometry wins for mapped surfaces. Before the first buffer, an
// explicitly selected fullscreen head is the best available preference.
static inline uint32_t output_preferred_scale(const struct output_head *heads, unsigned count,
                                              uint32_t mask, const struct output_head *requested) {
  uint32_t scale = SCALE_UNIT;
  if (!mask && count) mask = requested && requested->index < count ? 1u << requested->index : 1;
  for (unsigned i = 0; i < count; i++)
    if ((mask & (1u << i)) && heads[i].mode.scale > scale) scale = heads[i].mode.scale;
  return scale;
}

bool scale_init(struct server *);
void scale_membership(struct surface *, uint32_t mask);
void logical_outputs_update(struct output_head *);
void logical_outputs_remove(struct output_head *);
void damage_include(struct rediwm_snap *bounds, struct rediwm_snap area);
struct rediwm_snap damage_local(struct rediwm_snap box, struct rediwm_snap area);
struct rediwm_snap output_damage(const uint32_t *previous, pixman_image_t *, struct rediwm_snap box,
                                 struct rediwm_snap dirty);
void output_name(struct output_mode *, unsigned index);
struct rediwm_snap output_pixels(const struct output_head *, struct rediwm_snap logical);
bool output_blit(pixman_image_t *image, pixman_image_t *mask, pixman_image_t *target,
                 const pixman_transform_t *base, struct rediwm_snap source, struct rediwm_snap destination);
bool output_layout(struct server *, const struct output_mode *modes, unsigned count);
void output_resized(struct server *);
void output_membership(struct scene_view *, uint32_t mask);
uint32_t output_intersections(struct server *, struct scene_view *);
struct rediwm_snap output_area(struct surface *, bool whole);
bool output_contains(const struct server *, double x, double y);
void output_clamp(struct server *, double *x, double *y);
