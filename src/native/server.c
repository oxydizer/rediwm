// Single Pixman output.
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "xdg-server.h"
#include "surface_layout.h"
#include "surface_transform.h"
#include "server.h"

extern uint32_t frame_time_ms(void);

static void send_mode(struct server *server, struct wl_resource *output) {
  wl_output_send_mode(output, WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED,
      pixman_image_get_width(server->output), pixman_image_get_height(server->output), 0);
  if (wl_resource_get_version(output) >= WL_OUTPUT_DONE_SINCE_VERSION)
    wl_output_send_done(output);
}

void output_resized(struct server *server) {
  struct wl_resource *output;
  wl_resource_for_each(output, &server->output_bindings) send_mode(server, output);
}

static void output_gone(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static void destroy(struct wl_client *client, struct wl_resource *resource);

static void bind_output(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_output_interface requests = {.release = destroy};
  struct server *server = data;
  struct wl_resource *output = wl_resource_create(client, &wl_output_interface, version, id);
  if (!output) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(output, &requests, server, output_gone);
  wl_list_insert(&server->output_bindings, wl_resource_get_link(output));
  wl_output_send_geometry(output, 0, 0, 0, 0, WL_OUTPUT_SUBPIXEL_UNKNOWN, "RediWM",
                          server->nested ? "Nested" : "Headless", WL_OUTPUT_TRANSFORM_NORMAL);
  if (version >= WL_OUTPUT_NAME_SINCE_VERSION) {
    wl_output_send_name(output, "NATIVE-1");
    wl_output_send_description(output, "RediWM virtual output");
  }
  if (version >= WL_OUTPUT_SCALE_SINCE_VERSION) wl_output_send_scale(output, 1);
  send_mode(server, output);

  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->on_output && surface->base && wl_resource_get_client(surface->base) == client)
      wl_surface_send_enter(surface->base, output);
}

static void membership(struct surface *surface, bool visible) {
  if (surface->on_output == visible) return;
  surface->on_output = visible;
  if (!surface->base) return;
  struct wl_resource *output;
  wl_resource_for_each(output, &surface->server->output_bindings) {
    if (wl_resource_get_client(output) != wl_resource_get_client(surface->base)) continue;
    if (visible) wl_surface_send_enter(surface->base, output);
    else wl_surface_send_leave(surface->base, output);
  }
}

// Bottom to top in creation order. Intersect before converting coordinates
// to Pixman integers. Full repaint makes damage and opaque hints optional.
static void draw(struct surface *surface) {
  int width = surface->width, height = surface->height;
  int right = pixman_image_get_width(surface->server->output);
  int bottom = pixman_image_get_height(surface->server->output);
  bool visible = surface->top && surface->image && surface->x > -width && surface->x < right &&
                 surface->y > -height && surface->y < bottom;
  membership(surface, visible);
  if (!visible) return;
  int x = surface->x, y = surface->y;
  struct surface_crop crop = {x < 0 ? -x : 0, y < 0 ? -y : 0,
                             x > 0 ? right - x : right, y > 0 ? bottom - y : bottom};
  struct surface_layout layout = {0, 0, width, height, width, height};
  pixman_region32_t opaque;
  pixman_region32_init(&opaque);
  if (surface_layout_apply(&layout, crop, &opaque))
    pixman_image_composite32(PIXMAN_OP_OVER, surface->image, NULL, surface->server->output,
                             layout.x, layout.y, 0, 0, x + crop.x, y + crop.y,
                             layout.dest_width, layout.dest_height);
  pixman_region32_fini(&opaque);
}

static bool publish(struct server *server) {
  FILE *file = fopen(server->temporary, "wbx");
  if (!file) return false;
  bool ok = fwrite(pixman_image_get_data(server->output), sizeof(uint32_t),
                   WIDTH * HEIGHT, file) == WIDTH * HEIGHT;
  if (fclose(file) == 0 && ok && rename(server->temporary, server->path) == 0) return true;
  unlink(server->temporary);
  return false;
}

void repaint(struct server *server) {
  if (server->failed || !server->publish) return;
  uint32_t *pixels = pixman_image_get_data(server->output);
  int count = pixman_image_get_width(server->output) * pixman_image_get_height(server->output);
  for (int i = 0; i < count; i++) pixels[i] = 0xff000000;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) draw(surface);
  if (server->sync_focus) server->sync_focus(server->seat);
  if (!server->publish(server)) {
    perror("publish native output");
    server->failed = 1;
    wl_display_terminate(server->display);
  }
}

static void unmap(struct surface *surface) {
  wl_array_release(&surface->serials);
  wl_array_init(&surface->serials);
  surface->phase = INITIAL;
  surface->x = surface->y = 0;
  if (!surface->image) return;
  pixman_image_unref(surface->image);
  surface->image = NULL;
  repaint(surface->server);
}

static void clear_pending(struct surface *surface) {
  if (surface->pending) wl_list_remove(&surface->buffer_destroy.link);
  surface->pending = NULL;
  surface->attached = false;
}

static void buffer_gone(struct wl_listener *listener, void *data) {
  struct surface *surface = wl_container_of(listener, surface, buffer_destroy);
  clear_pending(surface);
}

static void attach(struct wl_client *client, struct wl_resource *resource,
                   struct wl_resource *buffer, int32_t x, int32_t y) {
  struct surface *surface = wl_resource_get_user_data(resource);
  clear_pending(surface);
  surface->attached = true;
  surface->dx = x;
  surface->dy = y;
  surface->pending = buffer;
  if (buffer) wl_resource_add_destroy_listener(buffer, &surface->buffer_destroy);
}

// Retain owned pixels, never client storage. Copy byte rows so offsets and
// padding need not satisfy Pixman's alignment requirements.
static pixman_image_t *snapshot(struct wl_client *client, struct wl_resource *resource) {
  struct wl_shm_buffer *buffer = wl_shm_buffer_get(resource);
  if (!buffer) {
    wl_client_post_implementation_error(client, "only SHM buffers are supported");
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

static void unlink_frame(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static void frame(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct wl_resource *callback = wl_resource_create(client, &wl_callback_interface, 1, id);
  if (!callback) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(callback, NULL, NULL, unlink_frame);
  wl_list_insert(surface->frames.prev, wl_resource_get_link(callback));
}

static void finish_frames(struct surface *surface, bool presented) {
  uint32_t time = frame_time_ms();
  while (!wl_list_empty(&surface->frames)) {
    struct wl_resource *callback = wl_resource_from_link(surface->frames.next);
    if (presented) wl_callback_send_done(callback, time);
    wl_resource_destroy(callback);
  }
}

// State requests may overlap. An ack consumes its serial and all earlier ones.
static void configure(struct surface *surface) {
  uint32_t *serial = wl_array_add(&surface->serials, sizeof *serial);
  if (!serial) return wl_resource_post_no_memory(surface->role);
  *serial = wl_display_next_serial(surface->server->display);
  struct wl_array states = {0};
  xdg_toplevel_send_configure(surface->top, 0, 0, &states);
  xdg_surface_send_configure(surface->role, *serial);
  if (surface->phase == INITIAL) surface->phase = CONFIGURED;
}

static void set_scale(struct wl_client *client, struct wl_resource *resource, int32_t scale) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (scale <= 0)
    return wl_resource_post_error(resource, WL_SURFACE_ERROR_INVALID_SCALE, "nonpositive scale");
  surface->pending_scale = scale;
}

static void set_transform(struct wl_client *client, struct wl_resource *resource, int32_t transform) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (transform < WL_OUTPUT_TRANSFORM_NORMAL || transform > WL_OUTPUT_TRANSFORM_FLIPPED_270)
    return wl_resource_post_error(resource, WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
  surface->pending_transform = transform;
}

// Keep the owned buffer unchanged so a later state-only commit can reinterpret it.
static bool apply_geometry(struct surface *surface) {
  int width = pixman_image_get_width(surface->image);
  int height = pixman_image_get_height(surface->image);
  int scale = surface->pending_scale;
  if (width % scale || height % scale) {
    wl_resource_post_error(surface->base, WL_SURFACE_ERROR_INVALID_SIZE, "buffer is not divisible by scale");
    return false;
  }
  surface->scale = scale;
  surface->transform = surface->pending_transform;
  bool swap = surface->transform & 1;
  surface->width = (swap ? height : width) / scale;
  surface->height = (swap ? width : height) / scale;

  // As in scene_output_draw, undo the client's buffer transform before
  // mapping the destination basis back to source pixels.
  enum wl_output_transform inverse = surface->transform;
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
      pixman_double_to_fixed((ux - u) * scale), pixman_double_to_fixed((uy - u) * scale),
      pixman_double_to_fixed(u * width)}, {
      pixman_double_to_fixed((vx - v) * scale), pixman_double_to_fixed((vy - v) * scale),
      pixman_double_to_fixed(v * height)}, {0, 0, pixman_fixed_1}}};
  if (!pixman_image_set_transform(surface->image, &matrix)) {
    wl_resource_post_no_memory(surface->base);
    return false;
  }
  return true;
}

static void commit(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->role && !surface->top)
    return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_NOT_CONSTRUCTED, "missing role");
  surface->limited = surface->pending_limited;
  if (surface->limited && !pixman_region32_copy(&surface->input, &surface->pending_input))
    return wl_client_post_no_memory(client);
  if (surface->pending) {
    if (surface->role && surface->phase != ACKED)
      return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_UNCONFIGURED_BUFFER, "configure first");
    pixman_image_t *image = snapshot(client, surface->pending);
    if (!image) return;
    if (surface->image) pixman_image_unref(surface->image);
    surface->image = image;
    if (!apply_geometry(surface)) return;
    surface->x += surface->dx;
    surface->y += surface->dy;
    wl_buffer_send_release(surface->pending);
    if (surface->top) repaint(surface->server);
  } else if (surface->attached && surface->image) {
    unmap(surface);
  } else if (surface->image && (surface->scale != surface->pending_scale ||
                                surface->transform != surface->pending_transform)) {
    if (!apply_geometry(surface)) return;
    if (surface->top) repaint(surface->server);
  } else if (surface->top && surface->image) {
    if (surface->server->sync_focus) surface->server->sync_focus(surface->server->seat);
  } else if (surface->top && surface->phase == INITIAL) {
    configure(surface);
  }
  clear_pending(surface);
  if (surface->top && surface->image && !surface->server->failed) finish_frames(surface, true);
}

// On disconnect libwayland may destroy the three resources in any order.
static void resource_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (resource == surface->base) {
    surface->base = NULL;
    clear_pending(surface);
    finish_frames(surface, false);
  }
  if (resource == surface->top) surface->top = NULL;
  if (resource == surface->role) {
    surface->role = NULL;
    surface->shell = NULL;
  }
  unmap(surface);
  if (!surface->base && !surface->role && !surface->top) {
    wl_list_remove(&surface->link);
    pixman_region32_fini(&surface->input);
    pixman_region32_fini(&surface->pending_input);
    free(surface);
  }
}

static struct wl_resource *create_version(struct wl_client *client, uint32_t id, uint32_t version,
                                  const struct wl_interface *interface,
                                  const void *requests, void *data, wl_resource_destroy_func_t gone) {
  struct wl_resource *resource = wl_resource_create(client, interface, version, id);
  if (resource) wl_resource_set_implementation(resource, requests, data, gone);
  else wl_client_post_no_memory(client);
  return resource;
}

static struct wl_resource *create(struct wl_client *client, uint32_t id,
                                  const struct wl_interface *interface,
                                  const void *requests, void *data, wl_resource_destroy_func_t gone) {
  return create_version(client, id, 1, interface, requests, data, gone);
}

static void destroy(struct wl_client *client, struct wl_resource *resource) {
  wl_resource_destroy(resource);
}

static void destroy_surface(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if ((resource == surface->base && surface->role) || (resource == surface->role && surface->top))
    return wl_client_post_implementation_error(client, "destroy role objects first");
  wl_resource_destroy(resource);
}

// No incremental damage or occlusion optimization yet.
static void rectangle(struct wl_client *client, struct wl_resource *resource,
                      int32_t x, int32_t y, int32_t width, int32_t height) {}
static void hint(struct wl_client *client, struct wl_resource *resource, struct wl_resource *value) {}

static void input_region(struct wl_client *client, struct wl_resource *resource,
                         struct wl_resource *region) {
  struct surface *surface = wl_resource_get_user_data(resource);
  surface->pending_limited = region != NULL;
  if (region && !pixman_region32_copy(&surface->pending_input, wl_resource_get_user_data(region)))
    wl_client_post_no_memory(client);
}

static void region_add(struct wl_client *client, struct wl_resource *resource,
                       int32_t x, int32_t y, int32_t width, int32_t height) {
  pixman_region32_t *region = wl_resource_get_user_data(resource);
  if (width > 0 && height > 0 && !pixman_region32_union_rect(region, region, x, y, width, height))
    wl_client_post_no_memory(client);
}

static void region_subtract(struct wl_client *client, struct wl_resource *resource,
                            int32_t x, int32_t y, int32_t width, int32_t height) {
  if (width <= 0 || height <= 0) return;
  pixman_region32_t *region = wl_resource_get_user_data(resource), cut;
  pixman_region32_init_rect(&cut, x, y, width, height);
  if (!pixman_region32_subtract(region, region, &cut)) wl_client_post_no_memory(client);
  pixman_region32_fini(&cut);
}

static void region_gone(struct wl_resource *resource) {
  pixman_region32_t *region = wl_resource_get_user_data(resource);
  pixman_region32_fini(region);
  free(region);
}

static void create_region(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct wl_region_interface requests = {
    .destroy = destroy, .add = region_add, .subtract = region_subtract};
  pixman_region32_t *region = malloc(sizeof *region);
  if (!region) return wl_client_post_no_memory(client);
  if (!create(client, id, &wl_region_interface, &requests, region, region_gone)) return free(region);
  pixman_region32_init(region);
}

static void create_surface(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct wl_surface_interface requests = {
      .destroy = destroy_surface, .attach = attach, .damage = rectangle, .frame = frame,
      .set_buffer_scale = set_scale, .set_buffer_transform = set_transform, .damage_buffer = rectangle,
      .set_opaque_region = hint, .set_input_region = input_region, .commit = commit};
  struct surface *surface = calloc(1, sizeof *surface);
  if (!surface) return wl_client_post_no_memory(client);
  surface->pending_scale = 1;
  surface->base = create_version(client, id, wl_resource_get_version(resource),
                                 &wl_surface_interface, &requests, surface, resource_gone);
  if (!surface->base) return free(surface);
  surface->server = wl_resource_get_user_data(resource);
  pixman_region32_init(&surface->input);
  pixman_region32_init(&surface->pending_input);
  surface->buffer_destroy.notify = buffer_gone;
  wl_array_init(&surface->serials);
  wl_list_init(&surface->frames);
  wl_list_insert(surface->server->surfaces.prev, &surface->link);
}

static void bind_compositor(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_compositor_interface requests = {
      .create_surface = create_surface, .create_region = create_region};
  create_version(client, id, version, &wl_compositor_interface, &requests, data, NULL);
}

// The headless policy leaves sizing to the client and ignores window hints.
static void text_hint(struct wl_client *client, struct wl_resource *resource, const char *text) {}
static void size_hint(struct wl_client *client, struct wl_resource *resource, int32_t width, int32_t height) {
  if (width < 0 || height < 0)
    wl_client_post_implementation_error(client, "negative size constraint");
}
static void minimize(struct wl_client *client, struct wl_resource *resource) {}
static void state_hint(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->phase != INITIAL) configure(surface);
}
static void fullscreen(struct wl_client *client, struct wl_resource *resource, struct wl_resource *output) {
  state_hint(client, resource);
}
static void move(struct wl_client *client, struct wl_resource *resource,
                 struct wl_resource *seat, uint32_t serial) {}
static void resize(struct wl_client *client, struct wl_resource *resource,
                   struct wl_resource *seat, uint32_t serial, uint32_t edges) {}
static void menu(struct wl_client *client, struct wl_resource *resource,
                 struct wl_resource *seat, uint32_t serial, int32_t x, int32_t y) {}

static void get_toplevel(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct xdg_toplevel_interface requests = {
      .destroy = destroy, .set_parent = hint, .set_title = text_hint, .set_app_id = text_hint,
      .show_window_menu = menu, .move = move, .resize = resize, .set_max_size = size_hint,
      .set_min_size = size_hint, .set_maximized = state_hint, .unset_maximized = state_hint,
      .set_fullscreen = fullscreen, .unset_fullscreen = state_hint, .set_minimized = minimize};
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->constructed)
    return wl_resource_post_error(resource, XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
  surface->top = create(client, id, &xdg_toplevel_interface, &requests, surface, resource_gone);
  surface->constructed = true;
}

static void ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  struct surface *surface = wl_resource_get_user_data(resource);
  struct wl_array *serials = &surface->serials;
  uint32_t *entry;
  wl_array_for_each(entry, serials) {
    if (*entry != serial) continue;
    serials->size -= (entry + 1 - (uint32_t *)serials->data) * sizeof *entry;
    memmove(serials->data, entry + 1, serials->size);
    surface->phase = ACKED;
    return;
  }
  wl_client_post_implementation_error(client, "unexpected configure serial");
}

static void positioner(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  wl_client_post_implementation_error(client, "positioners are unsupported");
}
static void popup(struct wl_client *client, struct wl_resource *resource, uint32_t id,
                  struct wl_resource *parent, struct wl_resource *position) {
  wl_client_post_implementation_error(client, "popups are unsupported");
}
static void pong(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {}

static void get_role(struct wl_client *client, struct wl_resource *resource,
                     uint32_t id, struct wl_resource *base) {
  static const struct xdg_surface_interface requests = {
      .destroy = destroy_surface, .get_toplevel = get_toplevel, .get_popup = popup,
      .set_window_geometry = rectangle, .ack_configure = ack};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->role || surface->image || surface->pending)
    return wl_resource_post_error(resource, XDG_WM_BASE_ERROR_ROLE, "surface already in use");
  surface->role = create(client, id, &xdg_surface_interface, &requests, surface, resource_gone);
  surface->shell = resource;
  surface->constructed = false;
}

static void destroy_shell(struct wl_client *client, struct wl_resource *resource) {
  struct server *server = wl_resource_get_user_data(resource);
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->shell == resource)
      return wl_resource_post_error(resource, XDG_WM_BASE_ERROR_DEFUNCT_SURFACES, "live xdg_surface");
  wl_resource_destroy(resource);
}

static void bind_shell(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct xdg_wm_base_interface requests = {
      .destroy = destroy_shell, .get_xdg_surface = get_role, .create_positioner = positioner, .pong = pong};
  create(client, id, &xdg_wm_base_interface, &requests, data, NULL);
}

static int stop(int signal_number, void *data) {
  wl_display_terminate(data);
  return 0;
}

void ready(struct server *server) {
  printf("ready %s\n", server->socket);
  fflush(stdout);
}

int run_server(const char *socket, struct nested *nested,
               bool (*start)(struct server *), void (*finish)(struct nested *)) {
  const char *runtime = getenv("XDG_RUNTIME_DIR");
  struct stat info;
  const char *allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";
  if (!runtime || *runtime != '/' || stat(runtime, &info) || !S_ISDIR(info.st_mode) ||
      info.st_uid != getuid() || (info.st_mode & 077) ||
      strncmp(socket, "native-", 7) || !socket[7] || strspn(socket, allowed) != strlen(socket) || strlen(socket) > 80) {
    fprintf(stderr, "require a private XDG_RUNTIME_DIR and socket name native-NAME\n");
    return 2;
  }
  umask(077);
  if (chdir(runtime) || !lstat(socket, &info)) {
    fprintf(stderr, "runtime unavailable or socket already exists\n");
    return 1;
  }
  struct server server = {.socket = socket, .nested = nested, .publish = publish};
  snprintf(server.path, sizeof server.path, "%s.argb", socket);
  snprintf(server.temporary, sizeof server.temporary, "%s.tmp", socket);
  if (!nested && !lstat(server.path, &info)) return 1;
  wl_list_init(&server.surfaces);
  wl_list_init(&server.output_bindings);
  server.display = wl_display_create();
  if (!server.display) return 1;
  struct wl_event_loop *loop = wl_display_get_event_loop(server.display);
  struct wl_event_source *term = wl_event_loop_add_signal(loop, SIGTERM, stop, server.display);
  struct wl_event_source *interrupt = wl_event_loop_add_signal(loop, SIGINT, stop, server.display);
  server.output = pixman_image_create_bits(PIXMAN_a8r8g8b8, WIDTH, HEIGHT, NULL, 0);
  if (!term || !interrupt || !server.output || wl_display_init_shm(server.display) ||
      !wl_global_create(server.display, &wl_output_interface, 4, &server, bind_output) ||
      !wl_global_create(server.display, &wl_compositor_interface, 4, &server, bind_compositor) ||
      !wl_global_create(server.display, &xdg_wm_base_interface, 1, &server, bind_shell) ||
      wl_display_add_socket(server.display, socket)) {
    fprintf(stderr, "cannot initialize native output\n");
    server.failed = 1;
  } else {
    if (nested) {
      if (!start(&server)) {
        fprintf(stderr, "cannot start nested output\n");
        server.failed = 1;
      }
    } else {
      repaint(&server);
      if (!server.failed) ready(&server);
    }
    if (!server.failed) wl_display_run(server.display);
    server.publish = NULL; // Suppress repaints while destroying clients.
    wl_display_destroy_clients(server.display);
    if (nested) finish(nested);
    else unlink(server.path);
  }
  if (interrupt) wl_event_source_remove(interrupt);
  if (term) wl_event_source_remove(term);
  wl_display_destroy(server.display);
  if (server.output) pixman_image_unref(server.output);
  return server.failed;
}

int run_headless(const char *socket) {
  return run_server(socket, NULL, NULL, NULL);
}
