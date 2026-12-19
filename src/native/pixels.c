#include <stdlib.h>
#include <string.h>
#include "server.h"
#include "single-pixel-buffer-server.h"
#include "alpha-modifier-server.h"

static const struct wl_buffer_interface pixel_requests = {.destroy = destroy_request};

static void pixel_gone(struct wl_resource *resource) {
  free(wl_resource_get_user_data(resource));
}

static uint32_t channel(uint32_t value) {
  return ((uint64_t)value * UINT8_MAX + UINT32_MAX / 2) / UINT32_MAX;
}

static void create_pixel(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                         uint32_t r, uint32_t g, uint32_t b, uint32_t a) {
  uint32_t *pixel = malloc(sizeof *pixel);
  if (!pixel) return wl_client_post_no_memory(client);
  // Protocol channels are already premultiplied.
  *pixel = channel(a) << 24 | channel(r) << 16 | channel(g) << 8 | channel(b);
  if (!create_resource(client, id, &wl_buffer_interface, &pixel_requests, pixel, pixel_gone)) free(pixel);
}

static void bind_pixels(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_single_pixel_buffer_manager_v1_interface requests = {
    .destroy = destroy_request, .create_u32_rgba_buffer = create_pixel};
  create_resource(client, id, &wp_single_pixel_buffer_manager_v1_interface, &requests, NULL, NULL);
}

static void set_multiplier(struct wl_client *client, struct wl_resource *resource, uint32_t opacity) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface)
    return wl_resource_post_error(resource, WP_ALPHA_MODIFIER_SURFACE_V1_ERROR_NO_SURFACE, "surface destroyed");
  surface->pending_opacity = opacity;
}

static void modifier_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->alpha_modifier = NULL;
  surface->pending_opacity = UINT32_MAX;
}

static void get_modifier(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                         struct wl_resource *base) {
  static const struct wp_alpha_modifier_surface_v1_interface requests = {
    .destroy = destroy_request, .set_multiplier = set_multiplier};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->alpha_modifier)
    return wl_resource_post_error(manager, WP_ALPHA_MODIFIER_V1_ERROR_ALREADY_CONSTRUCTED, "duplicate modifier");
  surface->alpha_modifier = create_resource(client, id, &wp_alpha_modifier_surface_v1_interface,
                                             &requests, surface, modifier_gone);
}

static void bind_alpha(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_alpha_modifier_v1_interface requests = {
    .destroy = destroy_request, .get_surface = get_modifier};
  create_resource(client, id, &wp_alpha_modifier_v1_interface, &requests, NULL, NULL);
}

bool init_pixels(struct server *server) {
  return wl_global_create(server->display, &wp_single_pixel_buffer_manager_v1_interface, 1, server, bind_pixels) &&
         wl_global_create(server->display, &wp_alpha_modifier_v1_interface, 1, server, bind_alpha);
}

static uint16_t opacity_mask(uint32_t opacity) {
  return ((uint64_t)opacity * UINT16_MAX + UINT32_MAX / 2) / UINT32_MAX;
}

void apply_opacity(struct surface *surface, uint32_t opacity) {
  if (surface->opacity == opacity) return;
  pixman_image_t *mask = NULL;
  if (opacity && opacity != UINT32_MAX) {
    pixman_color_t color = {.alpha = opacity_mask(opacity)};
    mask = pixman_image_create_solid_fill(&color);
    if (!mask) return wl_resource_post_no_memory(surface->base);
  }
  if (surface->visual.mask) pixman_image_unref(surface->visual.mask);
  surface->visual.mask = mask;
  surface->opacity = opacity;
  // Keep the resolved item consistent with Pixman's eight-bit blend mask.
  uint8_t alpha = opacity_mask(opacity) >> 8;
  rediwm_buffer_set_alpha_multiplier(surface->visual.buffer, alpha / (float)UINT8_MAX);
}

// Retain owned pixels, never client storage. Copy byte rows so offsets and
// padding need not satisfy Pixman's alignment requirements.
pixman_image_t *snapshot(struct wl_client *client, struct wl_resource *resource) {
  if (wl_resource_instance_of(resource, &wl_buffer_interface, &pixel_requests)) {
    pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, 1, 1, NULL, 0);
    if (!image) wl_client_post_no_memory(client);
    else *pixman_image_get_data(image) = *(uint32_t *)wl_resource_get_user_data(resource);
    return image;
  }
  struct wl_shm_buffer *buffer = wl_shm_buffer_get(resource);
  if (!buffer) {
    wl_client_post_implementation_error(client, "expected an SHM or single-pixel buffer");
    return NULL;
  }
  int width = wl_shm_buffer_get_width(buffer), height = wl_shm_buffer_get_height(buffer);
  int stride = wl_shm_buffer_get_stride(buffer);
  uint32_t format = wl_shm_buffer_get_format(buffer);
  if (width <= 0 || height <= 0 || width > MAX_SIDE || height > MAX_SIDE ||
      stride < width * 4 || (format != WL_SHM_FORMAT_XRGB8888 && format != WL_SHM_FORMAT_ARGB8888)) {
    wl_client_post_implementation_error(client, "unsupported SHM dimensions, stride or format");
    return NULL;
  }
  pixman_image_t *image = pixman_image_create_bits(
      format == WL_SHM_FORMAT_XRGB8888 ? PIXMAN_x8r8g8b8 : PIXMAN_a8r8g8b8,
      width, height, NULL, 0);
  if (!image) {
    wl_client_post_no_memory(client);
    return NULL;
  }
  wl_shm_buffer_begin_access(buffer);
  const unsigned char *source = wl_shm_buffer_get_data(buffer);
  for (int y = 0; y < height; y++)
    memcpy(pixman_image_get_data(image) + y * width, source + (size_t)y * stride, width * 4);
  wl_shm_buffer_end_access(buffer);
  return image;
}
