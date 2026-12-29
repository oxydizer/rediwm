#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <pixman.h>

struct server;
struct surface;
struct update;
struct scene_view;
struct output_head;

// Transfer selectors consumed by the shared client_color.glsl shader.
enum transfer { TRANSFER_GAMMA22 = 0, TRANSFER_SRGB = 1, TRANSFER_PQ = 2, TRANSFER_LINEAR = 4 };
struct color_signal {
  enum transfer transfer;
  bool wide;
  bool tagged; /* explicit client description, independent of conversion */
};

bool color_init(struct server *);
void color_output_hdr(struct output_head *, float white, uint16_t peak);
void color_membership(struct surface *);
void color_output_gone(struct output_head *);
void color_forget(struct surface *);
bool color_apply(struct surface *, const struct update *);
bool color_uniforms(const struct scene_view *, float params[4], float hdr_white);
pixman_image_t *color_software(struct scene_view *);
