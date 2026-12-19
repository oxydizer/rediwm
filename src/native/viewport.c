// wp_viewport source coordinates are in transformed, scale-adjusted units.
#include "server.h"
#include "surface_transform.h"
#include "viewporter-server.h"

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
    .destroy = destroy_request, .set_source = source, .set_destination = destination};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->viewport)
    return wl_resource_post_error(manager, WP_VIEWPORTER_ERROR_VIEWPORT_EXISTS, "duplicate viewport");
  surface->viewport = create_resource(client, id, &wp_viewport_interface, &requests, surface, viewport_gone);
}

static void bind_viewporter(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_viewporter_interface requests = {.destroy = destroy_request, .get_viewport = get_viewport};
  create_resource(client, id, &wp_viewporter_interface, &requests, NULL, NULL);
}

bool init_viewporter(struct server *server) {
  return wl_global_create(server->display, &wp_viewporter_interface, 1, server, bind_viewporter) != NULL;
}

// Keep the owned pixels unchanged so state-only commits can reinterpret them.
bool resolve_geometry(struct surface *surface, struct update *update) {
  struct surface_layout view = surface->view;
  if (!view.dest_width && (view.width != (int)view.width || view.height != (int)view.height)) {
    wl_resource_post_error(surface->viewport, WP_VIEWPORT_ERROR_BAD_SIZE, "fractional surface size");
    return false;
  }
  surface->geometry_dirty = false;
  if (!update->image) return true;
  int width = pixman_image_get_width(update->image);
  int height = pixman_image_get_height(update->image);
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
  update->width = view.dest_width ? view.dest_width : (int)view.width;
  update->height = view.dest_height ? view.dest_height : (int)view.height;
  update->client_width = update->width;
  update->client_height = update->height;
#ifdef REDIWM_NATIVE_XWAYLAND
  if (surface->xwayland) {
    struct rediwm_snap box = {.width = update->width, .height = update->height};
    native_x11_geometry(&box, surface->server->x11_scale, false);
    update->width = box.width;
    update->height = box.height;
  }
#endif
  update->transform = surface->pending_transform;
  struct rediwm_source_box pixels = {view.x * scale, view.y * scale, view.width * scale, view.height * scale};
  if (pixel_mapping(surface_inverse(update->transform), width, height, pixels, update->width,
                    update->height, &update->matrix, &update->source)) return true;
  wl_resource_post_error(surface->base, WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
  return false;
}

// Map destination pixels back to the untransformed image. Clients undo
// their buffer transform, while scanout uses the configured output transform.
bool pixel_mapping(enum wl_output_transform transform, int width, int height,
                   struct rediwm_source_box view, int dest_width, int dest_height,
                   pixman_transform_t *matrix, struct rediwm_source_box *crop) {
  double dx = view.width / dest_width, dy = view.height / dest_height;
  double u, v, ux, vx, uy, vy;
  if (!surface_source_uv(transform, 0, 0, &u, &v) ||
      !surface_source_uv(transform, 1, 0, &ux, &vx) ||
      !surface_source_uv(transform, 0, 1, &uy, &vy)) return false;
  double origin_x = u * width + (ux - u) * view.x + (uy - u) * view.y;
  double origin_y = v * height + (vx - v) * view.x + (vy - v) * view.y;
  if (crop) {
    double span_x = (ux - u) * view.width + (uy - u) * view.height;
    double span_y = (vx - v) * view.width + (vy - v) * view.height;
    *crop = (struct rediwm_source_box){
        origin_x + fmin(0, span_x), origin_y + fmin(0, span_y), fabs(span_x), fabs(span_y)};
  }
  *matrix = (pixman_transform_t){{{
      pixman_double_to_fixed((ux - u) * dx), pixman_double_to_fixed((uy - u) * dy),
      pixman_double_to_fixed(origin_x)}, {
      pixman_double_to_fixed((vx - v) * dx), pixman_double_to_fixed((vy - v) * dy),
      pixman_double_to_fixed(origin_y)}, {0, 0, pixman_fixed_1}}};
  return true;
}
