// wp_viewport source coordinates are in transformed, scale-adjusted units.
#include "server.h"
#include "surface_transform.h"
#include "viewporter-server.h"

static void destroy(struct wl_client *client, struct wl_resource *resource) {
  wl_resource_destroy(resource);
}

static struct surface *owner(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) wl_resource_post_error(resource, WP_VIEWPORT_ERROR_NO_SURFACE, "surface destroyed");
  return surface;
}

static void source(struct wl_client *client, struct wl_resource *resource,
                   wl_fixed_t x, wl_fixed_t y, wl_fixed_t width, wl_fixed_t height) {
  struct surface *surface = owner(resource);
  if (!surface) return;
  if (x == wl_fixed_from_int(-1) && y == x && width == x && height == x)
    x = y = width = height = 0;
  else if (x < 0 || y < 0 || width <= 0 || height <= 0)
    return wl_resource_post_error(resource, WP_VIEWPORT_ERROR_BAD_VALUE, "invalid viewport source");
  surface->view.x = wl_fixed_to_double(x);
  surface->view.y = wl_fixed_to_double(y);
  surface->view.width = wl_fixed_to_double(width);
  surface->view.height = wl_fixed_to_double(height);
  surface->geometry_dirty = true;
}

static void destination(struct wl_client *client, struct wl_resource *resource,
                        int32_t width, int32_t height) {
  struct surface *surface = owner(resource);
  if (!surface) return;
  if (width == -1 && height == -1) width = height = 0;
  else if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, WP_VIEWPORT_ERROR_BAD_VALUE, "invalid viewport destination");
  surface->view.dest_width = width;
  surface->view.dest_height = height;
  surface->geometry_dirty = true;
}

static void viewport_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->viewport = NULL;
  surface->view = (struct surface_layout){0};
  surface->geometry_dirty = true;
}

static void get_viewport(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                         struct wl_resource *base) {
  static const struct wp_viewport_interface requests = {
    .destroy = destroy, .set_source = source, .set_destination = destination};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->viewport)
    return wl_resource_post_error(manager, WP_VIEWPORTER_ERROR_VIEWPORT_EXISTS, "duplicate viewport");
  surface->viewport = wl_resource_create(client, &wp_viewport_interface, 1, id);
  if (!surface->viewport) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(surface->viewport, &requests, surface, viewport_gone);
}

static void bind_viewporter(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_viewporter_interface requests = {.destroy = destroy, .get_viewport = get_viewport};
  struct wl_resource *manager = wl_resource_create(client, &wp_viewporter_interface, 1, id);
  if (!manager) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(manager, &requests, NULL, NULL);
}

bool init_viewporter(struct server *server) {
  return wl_global_create(server->display, &wp_viewporter_interface, 1, server, bind_viewporter) != NULL;
}

// Keep the owned pixels unchanged so state-only commits can reinterpret them.
bool apply_geometry(struct surface *surface) {
  struct surface_layout view = surface->view;
  if (!view.dest_width && (view.width != (int)view.width || view.height != (int)view.height)) {
    wl_resource_post_error(surface->viewport, WP_VIEWPORT_ERROR_BAD_SIZE, "fractional surface size");
    return false;
  }
  surface->geometry_dirty = false;
  if (!surface->image) return true;
  int width = pixman_image_get_width(surface->image);
  int height = pixman_image_get_height(surface->image);
  int scale = surface->pending_scale;
  if (width % scale || height % scale) {
    wl_resource_post_error(surface->base, WL_SURFACE_ERROR_INVALID_SIZE, "buffer is not divisible by scale");
    return false;
  }
  bool swap = surface->pending_transform & 1;
  int logical_width = (swap ? height : width) / scale;
  int logical_height = (swap ? width : height) / scale;
  if (!view.width) {
    view.width = logical_width;
    view.height = logical_height;
  }
  if (view.x + view.width > logical_width || view.y + view.height > logical_height) {
    wl_resource_post_error(surface->viewport, WP_VIEWPORT_ERROR_OUT_OF_BUFFER, "source outside buffer");
    return false;
  }
  surface->width = view.dest_width ? view.dest_width : (int)view.width;
  surface->height = view.dest_height ? view.dest_height : (int)view.height;
  double dx = view.width * scale / surface->width;
  double dy = view.height * scale / surface->height;
  double x = view.x * scale, y = view.y * scale;
  // As in scene_output_draw, undo the client's buffer transform before
  // mapping the destination basis back to source pixels.
  enum wl_output_transform inverse = surface->pending_transform;
  if (inverse == WL_OUTPUT_TRANSFORM_90) inverse = WL_OUTPUT_TRANSFORM_270;
  else if (inverse == WL_OUTPUT_TRANSFORM_270) inverse = WL_OUTPUT_TRANSFORM_90;
  double u, v, ux, vx, uy, vy;
  if (!surface_source_uv(inverse, 0, 0, &u, &v) ||
      !surface_source_uv(inverse, 1, 0, &ux, &vx) ||
      !surface_source_uv(inverse, 0, 1, &uy, &vy)) {
    wl_resource_post_error(surface->base, WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
    return false;
  }
  pixman_transform_t matrix = {{{
      pixman_double_to_fixed((ux - u) * dx), pixman_double_to_fixed((uy - u) * dy),
      pixman_double_to_fixed(u * width + (ux - u) * x + (uy - u) * y)}, {
      pixman_double_to_fixed((vx - v) * dx), pixman_double_to_fixed((vy - v) * dy),
      pixman_double_to_fixed(v * height + (vx - v) * x + (vy - v) * y)}, {0, 0, pixman_fixed_1}}};
  if (!pixman_image_set_transform(surface->image, &matrix)) {
    wl_resource_post_no_memory(surface->base);
    return false;
  }
  return true;
}
