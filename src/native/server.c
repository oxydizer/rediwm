// One virtual output with a shared layout for the native renderers.
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <time.h>
#include "xdg-server.h"
#include "server.h"
#ifdef REDIWM_NATIVE_GLES
#include "gles.h"
#include "dmabuf.h"
#include "sync.h"
#endif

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

static void bind_output(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_output_interface requests = {.release = destroy_request};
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
    if (surface->visual.on_output && surface->base && wl_resource_get_client(surface->base) == client)
      wl_surface_send_enter(surface->base, output);
}

static void membership(struct scene_view *view, bool visible) {
  if (view->on_output == visible) return;
  view->on_output = visible;
  struct surface *surface = view->surface;
  if (!surface || !surface->base) return;
  struct wl_resource *output;
  wl_resource_for_each(output, &surface->server->output_bindings) {
    if (wl_resource_get_client(output) != wl_resource_get_client(surface->base)) continue;
    if (visible) wl_surface_send_enter(surface->base, output);
    else wl_surface_send_leave(surface->base, output);
  }
}

// Bottom to top in creation order. Intersect before converting coordinates
// to Pixman integers. Full repaint makes damage and opaque hints optional.
static void layout_view(struct server *server, struct scene_view *view) {
  int width = view->box.width, height = view->box.height;
  int right = pixman_image_get_width(server->output);
  int bottom = pixman_image_get_height(server->output);
  bool visible = view->box.x > -width && view->box.x < right &&
                 view->box.y > -height && view->box.y < bottom;
  membership(view, visible);
  if (!visible) return;
  int x = view->box.x, y = view->box.y;
  struct surface_crop crop = {x < 0 ? -x : 0, y < 0 ? -y : 0,
                             x > 0 ? right - x : right, y > 0 ? bottom - y : bottom};
  struct surface_layout layout = {0, 0, width, height, width, height};
  pixman_region32_t opaque;
  pixman_region32_init(&opaque);
  bool valid = surface_layout_apply(&layout, crop, &opaque);
  pixman_region32_fini(&opaque);
  view->layout = valid ? layout : (struct surface_layout){0};
}

static void software_frame(struct server *server) {
  uint32_t *pixels = pixman_image_get_data(server->output);
  int count = pixman_image_get_width(server->output) * pixman_image_get_height(server->output);
  for (int i = 0; i < count; i++) pixels[i] = 0xff000000;
  struct scene_view *view;
  wl_list_for_each(view, &server->stack, link) {
    if (!view->on_output || !view->item.content.opacity) continue;
#ifdef REDIWM_NATIVE_GLES
    if (!gles_materialize(view->buffer->image)) {
      fprintf(stderr, "native DMA-BUF readback failed\n");
      server->failed = 1;
      wl_display_terminate(server->display);
      return;
    }
#endif
    const struct surface_layout *layout = &view->layout;
    pixman_image_composite32(PIXMAN_OP_OVER, view->buffer->image, view->mask, server->output,
                             layout->x, layout->y, 0, 0, view->box.x + (int)layout->x,
                             view->box.y + (int)layout->y, layout->dest_width, layout->dest_height);
  }
}

static bool publish(struct server *server) {
  FILE *file = fopen(server->temporary, "wbx");
  if (!file) return false;
  bool ok = fwrite(pixman_image_get_data(server->output), sizeof(uint32_t),
                   WIDTH * HEIGHT, file) == WIDTH * HEIGHT;
  if (fclose(file) == 0 && ok && rename(server->temporary, server->path) == 0) {
    snapshot_presented(server);
    return true;
  }
  unlink(server->temporary);
  return false;
}

void repaint(struct server *server) {
  if (server->failed || !server->publish) return;
  struct surface *surface;
  tree_stack(server);
  wl_list_for_each(surface, &server->surfaces, link)
    if (!surface->root) membership(&surface->visual, false);
  struct scene_view *view;
  wl_list_for_each(view, &server->stack, link) layout_view(server, view);
#ifdef REDIWM_NATIVE_GLES
  if (!gles_frame(server))
#endif
    software_frame(server);
  if (server->failed) return;
  if (server->sync_focus) server->sync_focus(server->seat);
  if (!server->publish(server)) {
    perror("publish native output");
    server->failed = 1;
    wl_display_terminate(server->display);
  } else schedule_callbacks(server);
}

static void reset_role(struct surface *surface) {
  wl_array_release(&surface->serials);
  wl_array_init(&surface->serials);
  surface->phase = INITIAL;
  free(surface->app_id);
  surface->app_id = NULL;
}

static void unmap(struct surface *surface) {
  reset_role(surface);
  surface->visual.box = (struct rediwm_snap){0};
  if (surface->latest) pixman_image_unref(surface->latest);
  surface->latest = NULL;
  if (!surface->visual.buffer->image) return;
  rediwm_node_set_enabled(&surface->tree->node, false);
  rediwm_node_set_position(&surface->tree->node, 0, 0);
  rediwm_buffer_set_image(surface->visual.buffer, NULL);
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

static void finish_frames(struct wl_list *frames, bool presented, uint32_t time) {
  while (!wl_list_empty(frames)) {
    struct wl_resource *callback = wl_resource_from_link(frames->next);
    if (presented) wl_callback_send_done(callback, time);
    wl_resource_destroy(callback);
  }
}

void discard_frames(struct wl_list *frames) {
  finish_frames(frames, false, 0);
}

void frame_ready(struct server *server) {
  server->frame_pending = false;
  uint32_t time = frame_time_ms();
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->root) finish_frames(&surface->committed_frames, true, time);
}

static int headless_tick(void *data) {
  frame_ready(data);
  return 0;
}

// Round up to the next 60 Hz boundary. A callback-only commit neither
// republishes the image nor starts a recurring timer.
static bool request_tick(struct server *server) {
  enum { ticks_per_second = 60, ms_per_second = 1000 };
  uint32_t phase = (frame_time_ms() % ms_per_second) * ticks_per_second % ms_per_second;
  int delay = (ms_per_second - phase + ticks_per_second - 1) / ticks_per_second;
  return wl_event_source_timer_update(server->frame_timer, delay) == 0;
}

void schedule_callbacks(struct server *server) {
  if (!server->publish || server->failed || server->frame_pending) return;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->root || wl_list_empty(&surface->committed_frames)) continue;
    server->frame_pending = true;
    if (!server->request_frame(server)) {
      server->failed = 1;
      wl_display_terminate(server->display);
    }
    return;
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
  surface->geometry_dirty |= surface->pending_scale != scale;
  surface->pending_scale = scale;
}

static void set_transform(struct wl_client *client, struct wl_resource *resource, int32_t transform) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (transform < WL_OUTPUT_TRANSFORM_NORMAL || transform > WL_OUTPUT_TRANSFORM_FLIPPED_270)
    return wl_resource_post_error(resource, WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
  surface->geometry_dirty |= surface->pending_transform != transform;
  surface->pending_transform = transform;
}

static void commit(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->role && !surface->top)
    return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_NOT_CONSTRUCTED, "missing role");
#ifdef REDIWM_NATIVE_GLES
  if (!timeline_validate(surface)) return;
#endif
  bool dirty = surface->attached || surface->geometry_dirty;
  if (surface->attached) {
    if (surface->pending && surface->role && surface->phase != ACKED)
      return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_UNCONFIGURED_BUFFER, "configure first");
    pixman_image_t *image = NULL;
    if (surface->pending) {
#ifdef REDIWM_NATIVE_GLES
      if (dma_resource(surface->pending)) {
        image = dma_acquire(client, surface);
      } else
#endif
      {
        image = snapshot(client, surface->pending);
        if (image) wl_buffer_send_release(surface->pending);
      }
      if (!image) return;
    } else if (surface->top && surface->latest) {
      reset_role(surface);
    }
    if (surface->latest) pixman_image_unref(surface->latest);
    surface->latest = image;
  } else if (surface->top && surface->phase == INITIAL) {
    configure(surface);
  }
  tree_commit(surface, dirty);
  clear_pending(surface);
}

// On disconnect libwayland may destroy the three resources in any order.
static void resource_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (resource == surface->base) {
    if (surface->alpha_modifier) wl_resource_set_user_data(surface->alpha_modifier, NULL);
    if (surface->visual.mask) pixman_image_unref(surface->visual.mask);
    surface->visual.mask = NULL;
    if (surface->viewport) wl_resource_set_user_data(surface->viewport, NULL);
    surface->viewport = NULL;
    surface->base = NULL;
    clear_pending(surface);
    discard_frames(&surface->frames);
    discard_frames(&surface->committed_frames);
    tree_destroy(surface);
  }
  if (resource == surface->top) {
    tree_cancel(surface);
    surface->top = NULL;
  }
  if (resource == surface->role) {
    surface->role = NULL;
    surface->shell = NULL;
  }
  unmap(surface);
  if (!surface->base && !surface->role && !surface->top) {
    wl_list_remove(&surface->link);
    rediwm_node_destroy(&surface->tree->node);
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

struct wl_resource *create_resource(struct wl_client *client, uint32_t id,
                                  const struct wl_interface *interface,
                                  const void *requests, void *data, wl_resource_destroy_func_t gone) {
  return create_version(client, id, 1, interface, requests, data, gone);
}

void destroy_request(struct wl_client *client, struct wl_resource *resource) {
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
    .destroy = destroy_request, .add = region_add, .subtract = region_subtract};
  pixman_region32_t *region = malloc(sizeof *region);
  if (!region) return wl_client_post_no_memory(client);
  if (!create_resource(client, id, &wl_region_interface, &requests, region, region_gone)) return free(region);
  pixman_region32_init(region);
}

static void create_surface(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct wl_surface_interface requests = {
      .destroy = destroy_surface, .attach = attach, .damage = rectangle, .frame = frame,
      .set_buffer_scale = set_scale, .set_buffer_transform = set_transform, .damage_buffer = rectangle,
      .set_opaque_region = hint, .set_input_region = input_region, .commit = commit};
  struct surface *surface = calloc(1, sizeof *surface);
  if (!surface) return wl_client_post_no_memory(client);
  surface->opacity = surface->pending_opacity = UINT32_MAX;
  surface->pending_scale = 1;
  surface->server = wl_resource_get_user_data(resource);
  if (!tree_init(surface)) {
    free(surface);
    return wl_client_post_no_memory(client);
  }
  surface->base = create_version(client, id, wl_resource_get_version(resource),
                                 &wl_surface_interface, &requests, surface, resource_gone);
  if (!surface->base) {
    rediwm_node_destroy(&surface->tree->node);
    return free(surface);
  }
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
static void set_app_id(struct wl_client *client, struct wl_resource *resource, const char *text) {
  struct surface *surface = wl_resource_get_user_data(resource);
  char *id = strdup(text);
  if (!id) return wl_client_post_no_memory(client);
  free(surface->app_id);
  surface->app_id = id;
}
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
      .destroy = destroy_request, .set_parent = hint, .set_title = text_hint, .set_app_id = set_app_id,
      .show_window_menu = menu, .move = move, .resize = resize, .set_max_size = size_hint,
      .set_min_size = size_hint, .set_maximized = state_hint, .unset_maximized = state_hint,
      .set_fullscreen = fullscreen, .unset_fullscreen = state_hint, .set_minimized = minimize};
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->constructed)
    return wl_resource_post_error(resource, XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
  surface->top = create_version(client, id, wl_resource_get_version(resource),
                                 &xdg_toplevel_interface, &requests, surface, resource_gone);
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
  if (surface->role || surface->was_child || surface->visual.buffer->image || surface->pending)
    return wl_resource_post_error(resource, XDG_WM_BASE_ERROR_ROLE, "surface already in use");
  surface->role = create_version(client, id, wl_resource_get_version(resource),
                                 &xdg_surface_interface, &requests, surface, resource_gone);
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
  create_version(client, id, version, &xdg_wm_base_interface, &requests, data, NULL);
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
  wl_list_init(&server.stack);
  wl_list_init(&server.transactions);
  wl_list_init(&server.output_bindings);
  server.display = wl_display_create();
  if (!server.display) return 1;
  struct wl_event_loop *loop = wl_display_get_event_loop(server.display);
  struct wl_event_source *term = wl_event_loop_add_signal(loop, SIGTERM, stop, server.display);
  struct wl_event_source *interrupt = wl_event_loop_add_signal(loop, SIGINT, stop, server.display);
  if (!nested) {
    server.request_frame = request_tick;
    server.frame_timer = wl_event_loop_add_timer(loop, headless_tick, &server);
  }
  server.scene = rediwm_scene_create(NULL, NULL);
  server.output = pixman_image_create_bits(PIXMAN_a8r8g8b8, WIDTH, HEIGHT, NULL, 0);
  if (!server.scene || (!nested && !server.frame_timer) || !term || !interrupt || !server.output || wl_display_init_shm(server.display) ||
      (!nested && !init_presentation(&server, CLOCK_MONOTONIC)) ||
      !init_viewporter(&server) || !init_subcompositor(&server) || !init_pixels(&server) ||
      !wl_global_create(server.display, &wl_output_interface, 4, &server, bind_output) ||
      !wl_global_create(server.display, &wl_compositor_interface, 4, &server, bind_compositor) ||
      !wl_global_create(server.display, &xdg_wm_base_interface, 2, &server, bind_shell) ||
      wl_display_add_socket(server.display, socket)) {
    fprintf(stderr, "cannot initialize native output\n");
    server.failed = 1;
  } else {
#ifdef REDIWM_NATIVE_GLES
    server.graphics = gles_start(&server);
#endif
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
    desktop_finish(&server);
#ifdef REDIWM_NATIVE_GLES
    gles_finish(server.graphics);
#endif
    if (nested) finish(nested);
    else unlink(server.path);
  }
  if (server.frame_timer) wl_event_source_remove(server.frame_timer);
  if (interrupt) wl_event_source_remove(interrupt);
  if (term) wl_event_source_remove(term);
  rediwm_scene_destroy(server.scene);
  wl_display_destroy(server.display);
  if (server.output) pixman_image_unref(server.output);
  return server.failed;
}

int run_headless(const char *socket) {
  return run_server(socket, NULL, NULL, NULL);
}
