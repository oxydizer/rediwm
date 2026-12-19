// Logical coordinates are shared by the scene, input and wl_output.
// Heads form a horizontal row. Only the primary currently hosts shell UI.
#include <stdio.h>
#include <wayland-server-protocol.h>
#include "server.h"

static void send_mode(struct output_head *head, struct wl_resource *resource) {
  struct server *server = head->server;
  wl_output_send_geometry(resource, head->box.x, head->box.y,
                          head->mode.physical_width, head->mode.physical_height,
                          WL_OUTPUT_SUBPIXEL_UNKNOWN, "RediWM",
                          server->backend ? server->backend->model : "Headless", WL_OUTPUT_TRANSFORM_NORMAL);
  wl_output_send_mode(resource, WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED,
                      head->box.width, head->box.height, head->mode.refresh_mhz);
  if (wl_resource_get_version(resource) >= WL_OUTPUT_DONE_SINCE_VERSION)
    wl_output_send_done(resource);
}

void output_resized(struct server *server) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->top && surface->phase != INITIAL && (surface->maximized || surface->fullscreen))
      window_configure(surface);
}

static void output_gone(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static void bind_output(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_output_interface requests = {.release = destroy_request};
  struct output_head *head = data;
  struct server *server = head->server;
  struct wl_resource *resource = create_version(client, id, version, &wl_output_interface, &requests, head, output_gone);
  if (!resource) return;
  wl_list_insert(&server->output_bindings, wl_resource_get_link(resource));
  if (version >= WL_OUTPUT_NAME_SINCE_VERSION) {
    char name[32];
    snprintf(name, sizeof name, "NATIVE-%u", head->index + 1);
    wl_output_send_name(resource, name);
    wl_output_send_description(resource, server->backend ? server->backend->description : "RediWM virtual output");
  }
  if (version >= WL_OUTPUT_SCALE_SINCE_VERSION) wl_output_send_scale(resource, 1);
  send_mode(head, resource);
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if ((surface->visual.outputs & (1u << head->index)) && surface->base &&
        wl_resource_get_client(surface->base) == client) wl_surface_send_enter(surface->base, resource);
}

void output_membership(struct scene_view *view, uint32_t mask) {
  uint32_t changed = view->outputs ^ mask;
  view->outputs = mask;
  struct surface *surface = view->surface;
  if (!changed || !surface || !surface->base) return;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &surface->server->output_bindings) {
    struct output_head *head = wl_resource_get_user_data(resource);
    if (!head || !(changed & (1u << head->index)) ||
        wl_resource_get_client(resource) != wl_resource_get_client(surface->base)) continue;
    if (mask & (1u << head->index)) wl_surface_send_enter(surface->base, resource);
    else wl_surface_send_leave(surface->base, resource);
  }
}

static void remove_head(struct output_head *head) {
  struct server *server = head->server;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    output_membership(&surface->visual, surface->visual.outputs & ~(1u << head->index));
    if (surface->fullscreen_head == head) surface->fullscreen_head = NULL;
  }
  // Clients can hold an output resource beyond global removal. It must
  // never become a reference to a new monitor reusing this slot.
  struct wl_resource *resource;
  wl_resource_for_each(resource, &server->output_bindings)
    if (wl_resource_get_user_data(resource) == head) wl_resource_set_user_data(resource, NULL);
  wl_global_destroy(head->global);
  head->global = NULL;
}

bool output_layout(struct server *server, const struct output_mode *modes, unsigned count) {
  if (!count || count > MAX_HEADS) return false;
  int width = 0, height = 0;
  for (unsigned i = 0; i < count; i++) {
    if (modes[i].width < 1 || modes[i].height < 1 ||
        modes[i].width > MAX_SIDE || modes[i].height > MAX_SIDE) return false;
    width += modes[i].width;
    if (modes[i].height > height) height = modes[i].height;
  }
  // Bound the shared CPU and GL backing images independently of connector count.
  const int max_pixels = 2 * MAX_SIDE * MAX_SIDE;
  if (width > max_pixels / height) return false;
  if (!server->output || width != pixman_image_get_width(server->output) ||
      height != pixman_image_get_height(server->output)) {
    pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, NULL, 0);
    if (!image) return false;
    if (server->output) pixman_image_unref(server->output);
    server->output = image;
  }
  while (server->head_count > count) remove_head(&server->heads[--server->head_count]);
  int x = 0;
  for (unsigned i = 0; i < count; i++) {
    struct output_head *head = &server->heads[i];
    head->server = server;
    head->index = i;
    head->mode = modes[i];
    head->box = (struct rediwm_snap){x, 0, modes[i].width, modes[i].height};
    x += modes[i].width;
    if (!head->global) {
      head->global = wl_global_create(server->display, &wl_output_interface, 4, head, bind_output);
      if (!head->global) return false;
    }
  }
  server->head_count = count;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &server->output_bindings) {
    struct output_head *head = wl_resource_get_user_data(resource);
    if (head) send_mode(head, resource);
  }
  return true;
}

static int overlap(int a, int length, int b, int size) {
  int64_t end = (int64_t)a + length;
  if (end > b + size) end = b + size;
  int start = a > b ? a : b;
  return end > start ? (int)(end - start) : 0;
}

uint32_t output_intersections(struct server *server, struct scene_view *view) {
  struct rediwm_snap box = view->box;
  unsigned largest = 0;
  uint32_t mask = 0;
  view->primary = 0;
  for (unsigned i = 0; i < server->head_count; i++) {
    struct rediwm_snap head = server->heads[i].box;
    unsigned area = overlap(box.x, box.width, head.x, head.width) * overlap(box.y, box.height, head.y, head.height);
    if (!area) continue;
    mask |= 1u << i;
    if (area > largest) {
      largest = area;
      view->primary = i;
    }
  }
  return mask;
}

struct rediwm_snap output_area(struct surface *surface, bool whole) {
  struct server *server = surface->server;
  struct surface *root = surface->root ? surface->root : surface;
  struct output_head *head = whole ? root->fullscreen_head : NULL;
  if (!head) {
    unsigned index = root->visual.primary;
    head = &server->heads[index < server->head_count ? index : 0];
  }
  if (!whole && !head->index && server->work_area.width) return server->work_area;
  return head->box;
}

void output_clamp(struct server *server, double *x, double *y) {
  int width = pixman_image_get_width(server->output);
  if (*x < 0) *x = 0;
  if (*x >= width) *x = width - 1;
  for (unsigned i = 0; i < server->head_count; i++) {
    struct rediwm_snap box = server->heads[i].box;
    if (*x >= box.x + box.width) continue;
    if (*y < box.y) *y = box.y;
    if (*y >= box.y + box.height) *y = box.y + box.height - 1;
    return;
  }
}
