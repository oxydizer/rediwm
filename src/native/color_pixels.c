// Both GPU renderers use client_color.glsl for SDR and linear HDR passes.
// Pixman and cursorless window capture need the same mapping in CPU memory.
#include <math.h>
#include "server.h"

// The shader's mat3 constructor stores columns.
#include "../shaders/matrices.glsl"
#define mat3(...) { __VA_ARGS__ }
static const float to_709[9] = BT2020_TO_BT709;
#undef mat3

static const float pq_peak = 10000.f, sdr_white = 203.f;

bool color_apply(struct surface *surface, const struct update *update) {
  struct color_signal next = update->color;
  bool changed = next.transfer != surface->color.transfer || next.wide != surface->color.wide;
  surface->color = next;
  if (surface->converted) pixman_image_unref(surface->converted);
  surface->converted = NULL;
  surface->source_matrix = update->matrix;
  return changed;
}

static bool converts(const struct surface *surface) {
  return surface && (surface->color.transfer != TRANSFER_GAMMA22 || surface->color.wide);
}

bool color_uniforms(const struct scene_view *view, float params[4], float hdr_white) {
  if (!converts(view->surface)) return false;
  params[0] = view->surface->color.transfer;
  params[1] = view->surface->color.wide;
  params[2] = pq_peak / (hdr_white > 0 ? hdr_white : sdr_white);
  params[3] = hdr_white > 0 ? 0 : 1;
  return true;
}

static float linear(float signal, enum transfer transfer) {
  switch (transfer) {
    case TRANSFER_SRGB:
      return signal <= .04045f ? signal / 12.92f : powf((signal + .055f) / 1.055f, 2.4f);
    case TRANSFER_PQ: {
      float value = powf(signal, 1.f / 78.84375f);
      return powf(fmaxf(value - .8359375f, 0) / (18.8515625f - 18.6875f * value),
                  1.f / .1593017578125f) * (pq_peak / sdr_white);
    }
    case TRANSFER_LINEAR: return signal;
    default: return powf(signal, 2.2f);
  }
}

static uint32_t encode(float value, float scale, unsigned alpha) {
  return (uint32_t)lroundf(powf(fminf(1, fmaxf(0, value * scale)), 1.f / 2.2f) * alpha);
}

static uint32_t convert(uint32_t pixel, struct color_signal color) {
  unsigned alpha = pixel >> 24;
  if (!alpha) return 0;
  float r = linear(fminf(1, (float)((pixel >> 16) & 255) / alpha), color.transfer);
  float g = linear(fminf(1, (float)((pixel >> 8) & 255) / alpha), color.transfer);
  float b = linear(fminf(1, (float)(pixel & 255) / alpha), color.transfer);
  if (color.wide) {
    const float red = to_709[0] * r + to_709[3] * g + to_709[6] * b;
    const float green = to_709[1] * r + to_709[4] * g + to_709[7] * b;
    b = to_709[2] * r + to_709[5] * g + to_709[8] * b;
    r = red;
    g = green;
  }
  float scale = 1;
  if (color.transfer == TRANSFER_PQ || color.transfer == TRANSFER_LINEAR) {
    float peak = fmaxf(r, fmaxf(g, b));
    if (peak > .75f) scale = (1 - .0625f / (peak - .5f)) / peak;
  }
  return alpha << 24 | encode(r, scale, alpha) << 16 | encode(g, scale, alpha) << 8 | encode(b, scale, alpha);
}

pixman_image_t *color_software(struct scene_view *view) {
  struct surface *surface = view->surface;
  pixman_image_t *image = view->buffer->image;
  if (!converts(surface)) return image;
  if (surface->converted) return surface->converted;
  int width = pixman_image_get_width(image), height = pixman_image_get_height(image);
  pixman_image_t *result = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, NULL, 0);
  if (!result) return NULL;
  if (!pixman_image_set_transform(result, &surface->source_matrix)) {
    pixman_image_unref(result);
    return NULL;
  }
  uint32_t opaque = pixman_image_get_format(image) == PIXMAN_x8r8g8b8 ? 0xff000000 : 0;
  uint32_t previous = 0, converted = 0;
  for (int y = 0; y < height; y++) {
    const uint32_t *source = pixman_image_get_data(image) + y * (pixman_image_get_stride(image) / 4);
    uint32_t *row = pixman_image_get_data(result) + y * (pixman_image_get_stride(result) / 4);
    for (int x = 0; x < width; x++) {
      uint32_t pixel = source[x] | opaque;
      if (pixel != previous) converted = convert(pixel, surface->color);
      previous = pixel;
      row[x] = converted;
    }
  }
  surface->converted = result;
  return result;
}
