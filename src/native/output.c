// Logical coordinates are shared by the scene, input and wl_output.
// Heads form a horizontal row. Only the primary currently hosts shell UI.
#include <stdio.h>
#include <string.h>
#include <wayland-server-protocol.h>
#include "server.h"

// The previous frame is packed for one head. The current frame can
// span several monitors. Return damage in head-local physical pixels.
struct rediwm_snap output_damage(const uint32_t *previous, pixman_image_t *image, struct rediwm_snap box) {
  int width = box.width, height = box.height;
  int stride = pixman_image_get_stride(image) / 4;
  const uint32_t *pixels = pixman_image_get_data(image) + box.y * stride + box.x;
  int left = width, right = 0, top = height, bottom = 0;
  for (int y = 0; y < height; y++) {
    const uint32_t *old = previous + y * width;
    const uint32_t *next = pixels + y * stride;
    if (!memcmp(old, next, width * sizeof *old)) continue;
    if (top == height) top = y;
    bottom = y + 1;
    int x = 0;
    while (x < left && old[x] == next[x]) x++;
    left = x;
    x = width;
    while (x > right && old[x - 1] == next[x - 1]) x--;
    right = x;
  }
  if (bottom == 0) return (struct rediwm_snap){0};
  return (struct rediwm_snap){left, top, right - left, bottom - top};
}

void output_name(struct output_mode *mode, unsigned index) {
  if (!mode->name[0]) snprintf(mode->name, sizeof mode->name, "NATIVE-%u", index + 1);
}

static void send_mode(struct output_head *head, struct wl_resource *resource) {
  struct server *server = head->server;
  wl_output_send_geometry(resource, head->box.x, head->box.y,
                          head->mode.physical_width, head->mode.physical_height,
                          WL_OUTPUT_SUBPIXEL_UNKNOWN, "RediWM",
                          server->backend ? server->backend->model : "Headless", WL_OUTPUT_TRANSFORM_NORMAL);
  wl_output_send_mode(resource, WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED,
                      head->mode.width, head->mode.height, head->mode.refresh_mhz);
  if (wl_resource_get_version(resource) >= WL_OUTPUT_SCALE_SINCE_VERSION)
    wl_output_send_scale(resource, (head->mode.scale + SCALE_UNIT - 1) / SCALE_UNIT);
  if (wl_resource_get_version(resource) >= WL_OUTPUT_DONE_SINCE_VERSION)
    wl_output_send_done(resource);
}

void output_resized(struct server *server) {
  layer_arrange(server, true);
  lock_resize(server);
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
    wl_output_send_name(resource, head->mode.name);
    wl_output_send_description(resource, server->backend ? server->backend->description : "RediWM virtual output");
  }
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
  scale_membership(surface, mask);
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
  logical_outputs_remove(head);
  color_output_gone(head);
  layer_output_gone(head);
  lock_output_gone(head);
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

static int logical_extent(int pixels, uint32_t scale) {
  if (!scale) return pixels;
  int size = (pixels * SCALE_UNIT + scale / 2) / scale;
  return size > 0 ? size : 1;
}

// A floating window follows its connector or falls back to the primary.
static void relocate(struct server *server, const struct output_mode *modes, unsigned count) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->map_id || !is_window(surface)) continue;
    unsigned old = surface->visual.primary;
    if (old >= MAX_HEADS || !server->heads[old].mode.identity) continue;
    struct output_head *previous = &server->heads[old];
    int left = 0;
    unsigned next = 0;
    while (next < count && modes[next].identity != previous->mode.identity) {
      left += logical_extent(modes[next].width, modes[next].scale);
      next++;
    }
    if (next == count) {
      left = 0;
      next = 0;
    }
    surface->visual.primary = next;
    struct rediwm_snap box = window_bounds(surface);
    int64_t x = (int64_t)box.x - previous->box.x;
    int64_t y = (int64_t)box.y - previous->box.y;
    if (x >= logical_extent(modes[next].width, modes[next].scale) || x + box.width <= 0) x = 0;
    if (y >= logical_extent(modes[next].height, modes[next].scale) || y + box.height <= 0) y = 0;
    if (!surface->fullscreen && !surface->maximized)
      rediwm_node_set_position(&surface->tree->node,
          rediwm_node_coordinate(left + x - surface->window.geometry.x),
          rediwm_node_coordinate(y - surface->window.geometry.y));
    if (surface->restore.width && rediwm_snap_contains(previous->box, surface->restore.x, surface->restore.y))
      surface->restore.x = rediwm_node_coordinate((int64_t)surface->restore.x - previous->box.x + left);
  }
}

bool output_layout(struct server *server, const struct output_mode *modes, unsigned count) {
  if (count > MAX_HEADS) return false;
  if (!count) {
    while (server->head_count) remove_head(&server->heads[--server->head_count]);
    return true;
  }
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
  if (modes[0].identity) relocate(server, modes, count);
  while (server->head_count > count) remove_head(&server->heads[--server->head_count]);
  int x = 0, physical_x = 0;
  server->logical_height = 0;
  for (unsigned i = 0; i < count; i++) {
    struct output_head *head = &server->heads[i];
    if (head->global && head->mode.identity != modes[i].identity) remove_head(head);
    head->server = server;
    head->index = i;
    head->mode = modes[i];
    output_name(&head->mode, i);
    if (!head->mode.scale) head->mode.scale = SCALE_UNIT;
    head->pixels = (struct rediwm_snap){physical_x, 0, modes[i].width, modes[i].height};
    head->box = (struct rediwm_snap){x, 0, logical_extent(modes[i].width, head->mode.scale),
                                    logical_extent(modes[i].height, head->mode.scale)};
    x += head->box.width;
    physical_x += modes[i].width;
    if (head->box.height > server->logical_height) server->logical_height = head->box.height;
    if (!head->global) {
      wl_list_init(&head->logical_outputs);
      wl_list_init(&head->color_outputs);
      head->global = wl_global_create(server->display, &wl_output_interface, 4, head, bind_output);
      if (!head->global) return false;
    }
  }
  server->logical_width = x;
  server->head_count = count;
  for (unsigned i = 0; i < count; i++) logical_outputs_update(&server->heads[i]);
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
  // Preserve the last physical anchor across an all-disconnected period.
  if (!server->head_count) return 0;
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
  if (!whole && head->usable.width) return head->usable;
  if (!whole && !head->index && server->work_area.width) return server->work_area;
  return head->box;
}

// Round both edges relative to the head. Adjacent logical boxes then
// share an exact physical edge even at a non-integral density.
struct rediwm_snap output_pixels(const struct output_head *head, struct rediwm_snap logical) {
  const double dx = (double)head->pixels.width / head->box.width;
  const double dy = (double)head->pixels.height / head->box.height;
  double x = (double)logical.x - head->box.x;
  double y = (double)logical.y - head->box.y;
  struct rediwm_edges edges = {x * dx, y * dy, (x + logical.width) * dx, (y + logical.height) * dy};
  struct rediwm_snap box = rediwm_edges_snap(edges);
  box.x = rediwm_node_coordinate((int64_t)box.x + head->pixels.x);
  box.y = rediwm_node_coordinate((int64_t)box.y + head->pixels.y);
  return box;
}

bool output_blit(pixman_image_t *image, pixman_image_t *mask, pixman_image_t *target,
                 const pixman_transform_t *base, struct rediwm_snap source, struct rediwm_snap destination) {
  if (destination.width <= 0 || destination.height <= 0) return true;
  bool scaled = source.width != destination.width || source.height != destination.height;
  if (scaled) {
    // Crops can have large logical origins when a viewport stretches a
    // tiny buffer. Convert to fixed point only after applying its matrix.
    pixman_f_transform_t mapping, original, combined;
    pixman_f_transform_init_scale(&mapping, (double)source.width / destination.width,
                                  (double)source.height / destination.height);
    mapping.m[0][2] = source.x;
    mapping.m[1][2] = source.y;
    if (base) {
      pixman_f_transform_from_pixman_transform(&original, base);
      pixman_f_transform_multiply(&combined, &original, &mapping);
    }
    pixman_transform_t transform;
    if (!pixman_transform_from_pixman_f_transform(&transform, base ? &combined : &mapping) ||
        !pixman_image_set_transform(image, &transform)) return false;
    source.x = source.y = 0;
  }
  pixman_image_composite32(PIXMAN_OP_OVER, image, mask, target, source.x, source.y, 0, 0,
                           destination.x, destination.y, destination.width, destination.height);
  return !scaled || pixman_image_set_transform(image, base);
}

bool output_contains(const struct server *server, double x, double y) {
  for (unsigned i = 0; i < server->head_count; i++)
    if (rediwm_snap_contains(server->heads[i].box, x, y)) return true;
  return false;
}

void output_clamp(struct server *server, double *x, double *y) {
  int width = server->logical_width;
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
