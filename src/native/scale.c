// Keep physical modes, logical extents and preferred buffer density
// distinct. A surface spanning heads uses the highest intersected scale.
#include <wayland-server-protocol.h>
#include "server.h"
#include "fractional-scale-server.h"
#include "xdg-output-server.h"

static void preferred(struct surface *surface, uint32_t mask) {
  if (!surface->fractional) return;
  struct server *server = surface->server;
  uint32_t scale = SCALE_UNIT;
  if (!mask && server->head_count) mask = 1;
  for (unsigned i = 0; i < server->head_count; i++) {
    if ((mask & (1u << i)) && server->heads[i].mode.scale > scale)
      scale = server->heads[i].mode.scale;
  }
  if (scale == surface->preferred_scale) return;
  surface->preferred_scale = scale;
  wp_fractional_scale_v1_send_preferred_scale(surface->fractional, scale);
}

void scale_membership(struct surface *surface, uint32_t mask) {
  if (surface && surface->base) preferred(surface, mask);
}

static void fractional_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->fractional = NULL;
  surface->preferred_scale = 0;
}

static void get_fractional(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                           struct wl_resource *base) {
  static const struct wp_fractional_scale_v1_interface requests = {.destroy = destroy_request};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->fractional)
    return wl_resource_post_error(manager, WP_FRACTIONAL_SCALE_MANAGER_V1_ERROR_FRACTIONAL_SCALE_EXISTS,
                                  "surface already has a fractional scale object");
  surface->fractional = create_resource(client, id, &wp_fractional_scale_v1_interface,
                                        &requests, surface, fractional_gone);
  preferred(surface, surface->visual.outputs);
}

static void bind_fractional(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_fractional_scale_manager_v1_interface requests = {
      .destroy = destroy_request, .get_fractional_scale = get_fractional};
  create_resource(client, id, &wp_fractional_scale_manager_v1_interface, &requests, data, NULL);
}

static void logical_gone(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static void send_logical(struct output_head *head, struct wl_resource *resource) {
  struct rediwm_snap box = head->box;
#ifdef REDIWM_NATIVE_XWAYLAND
  struct server *server = head->server;
  if (wl_resource_get_client(resource) == server->xwayland) {
    box.x -= server->logical.x;
    box.y -= server->logical.y;
    native_x11_geometry(&box, server->x11_scale, true);
  }
#endif
  zxdg_output_v1_send_logical_position(resource, box.x, box.y);
  zxdg_output_v1_send_logical_size(resource, box.width, box.height);
  if (wl_resource_get_version(resource) < 3) zxdg_output_v1_send_done(resource);
}

void logical_outputs_update(struct output_head *head) {
  struct wl_resource *resource;
  wl_resource_for_each(resource, &head->logical_outputs) send_logical(head, resource);
}

void logical_outputs_remove(struct output_head *head) {
  struct wl_resource *resource, *next;
  wl_resource_for_each_safe(resource, next, &head->logical_outputs) {
    logical_gone(resource);
    wl_list_init(wl_resource_get_link(resource));
    wl_resource_set_user_data(resource, NULL);
  }
}

static void get_logical(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                        struct wl_resource *output) {
  static const struct zxdg_output_v1_interface requests = {.destroy = destroy_request};
  struct output_head *head = wl_resource_get_user_data(output);
  int version = wl_resource_get_version(manager);
  struct wl_resource *resource = create_version(client, id, version, &zxdg_output_v1_interface,
                                                &requests, head, logical_gone);
  if (!resource) return;
  if (!head) return wl_list_init(wl_resource_get_link(resource));
  wl_list_insert(&head->logical_outputs, wl_resource_get_link(resource));
  if (version >= ZXDG_OUTPUT_V1_NAME_SINCE_VERSION) {
    zxdg_output_v1_send_name(resource, head->mode.name);
    zxdg_output_v1_send_description(resource, head->server->backend ?
        head->server->backend->description : "RediWM virtual output");
  }
  send_logical(head, resource);
  if (version >= 3 && wl_resource_get_version(output) >= WL_OUTPUT_DONE_SINCE_VERSION) wl_output_send_done(output);
}

static void bind_logical(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zxdg_output_manager_v1_interface requests = {
      .destroy = destroy_request, .get_xdg_output = get_logical};
  create_version(client, id, version, &zxdg_output_manager_v1_interface, &requests, data, NULL);
}

bool scale_init(struct server *server) {
  return wl_global_create(server->display, &wp_fractional_scale_manager_v1_interface, 1, server, bind_fractional) &&
         wl_global_create(server->display, &zxdg_output_manager_v1_interface, 3, server, bind_logical);
}
