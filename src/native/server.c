// One output with a shared layout for the native renderers.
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
#include "desktop.h"
#ifdef REDIWM_NATIVE_GPU
#include "dmabuf.h"
#include "sync.h"
#endif
#ifdef REDIWM_NATIVE_GLES
#include "gles.h"
#elif defined(REDIWM_NATIVE_VULKAN)
#include "vulkan.h"
#endif


static bool layout_view(struct server *server, struct scene_view *view) {
  view->visible_outputs = 0;
  output_membership(view, output_intersections(server, view));
  if (!view->item.content.opacity) return true;
  struct rediwm_snap box = view->box;
  for (unsigned i = 0; i < server->head_count; i++) {
    if (!(view->outputs & (1u << i))) continue;
    struct output_head *head = &server->heads[i];
    int x = box.x < head->box.x ? head->box.x : box.x;
    int y = box.y < head->box.y ? head->box.y : box.y;
    struct surface_crop crop = {x - box.x, y - box.y, head->box.x + head->box.width - x,
                                head->box.y + head->box.height - y};
    struct surface_layout source = {0, 0, box.width, box.height, box.width, box.height};
    pixman_region32_t opaque;
    pixman_region32_init(&opaque);
    bool valid = surface_layout_apply(&source, crop, &opaque);
    pixman_region32_fini(&opaque);
    if (!valid) continue;
    struct scene_draw *draw = wl_array_add(&server->draws, sizeof *draw);
    if (!draw) return false;
    draw->view = view;
    draw->head = i;
    draw->source = source;
    draw->target = output_pixels(head, (struct rediwm_snap){x, y, source.dest_width, source.dest_height});
  }
  return true;
}

static bool composite(struct scene_view *view, pixman_image_t *target,
                      struct rediwm_snap source, struct rediwm_snap destination) {
#ifdef REDIWM_NATIVE_GPU
  if (!gpu_materialize(view->buffer->image)) return false;
#endif
  pixman_image_t *image = color_software(view);
  if (!image) return false;
  return output_blit(image, view->mask, target, view->surface ? &view->surface->source_matrix : NULL,
                     source, destination);
}

// Capture only this window's committed content and subsurfaces. Sampling
// the output here would include occluders, shell controls and popups.
bool compose_window(struct surface *window, pixman_image_t *target, struct rediwm_snap box) {
  struct scene_view *view;
  wl_list_for_each(view, &window->server->stack, link) {
    struct surface *surface = view->surface;
    if (!surface || surface->root != window || !view->item.content.opacity) continue;
    while (surface->parent) surface = surface->parent;
    if (surface != window) continue;
    int64_t x = (int64_t)view->box.x - box.x, y = (int64_t)view->box.y - box.y;
    if (x >= box.width || y >= box.height || x <= -view->box.width || y <= -view->box.height) continue;
    struct rediwm_snap source = {0, 0, view->box.width, view->box.height};
    if (!composite(view, target, source, (struct rediwm_snap){x, y, source.width, source.height})) return false;
  }
  return true;
}

void software_frame(struct server *server) {
  uint32_t *pixels = pixman_image_get_data(server->output);
  int stride = pixman_image_get_stride(server->output) / 4;
  struct rediwm_snap area = server->damage;
  pixman_region32_t clip;
  pixman_region32_init_rect(&clip, area.x, area.y, area.width, area.height);
  bool clipped = pixman_image_set_clip_region32(server->output, &clip);
  pixman_region32_fini(&clip);
  if (!clipped) {
    pixman_image_set_clip_region32(server->output, NULL);
    area = server->damage = full_frame(server);
  }
  for (int y = area.y; y < area.y + area.height; y++)
    for (int x = area.x; x < area.x + area.width; x++) pixels[y * stride + x] = 0xff000000;
  struct scene_draw *draw;
  wl_array_for_each(draw, &server->draws) {
    if (!draw_intersects(draw, area)) continue;
    const struct surface_layout *layout = &draw->source;
    struct rediwm_snap source = {layout->x, layout->y, layout->dest_width, layout->dest_height};
    if (!composite(draw->view, server->output, source, draw->target)) {
      fprintf(stderr, "native software composition failed\n");
      server->failed = 1;
      wl_display_terminate(server->display);
      break;
    }
  }
  pixman_image_set_clip_region32(server->output, NULL);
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

static void render(void *data) {
  struct server *server = data;
  server->render_idle = NULL;
  if (server->defer_render && server->defer_render(server)) return;
  if (server->failed || !server->publish) return;
  // Intermediate layouts within this dispatch may briefly hide a window.
  // Only discard feedback once its committed image really misses a frame.
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (!surface->visual.visible_outputs && !wl_list_empty(&surface->feedback)) discard_feedback(&surface->feedback);
  server->damage = frame_damage(server);
  bool direct = server->render_direct && server->render_direct(server);
  if (!direct && server->damage.width) {
#ifdef REDIWM_NATIVE_GLES
    if (!gles_frame(server))
#elif defined(REDIWM_NATIVE_VULKAN)
    if (!vulkan_frame(server))
#endif
      software_frame(server);
  }
  // A callback, cursor, capture or lock can still need publication.
  if (server->failed) return;
  if (!server->publish(server)) {
    perror("publish native output");
    server->failed = 1;
    wl_display_terminate(server->display);
  } else schedule_callbacks(server);
}

void repaint(struct server *server) {
  if (server->failed || !server->publish) return;
  struct surface *surface;
  popup_refresh(server);
  if (server->layer_count) layer_order(server);
  desktop_order(server);
  if (server->drag_icon) rediwm_node_raise_to_top(&server->drag_icon->tree->node);
  tree_stack(server);
  wl_list_for_each(surface, &server->surfaces, link) {
    if (surface->root) continue;
    surface->visual.visible_outputs = 0;
    output_membership(&surface->visual, 0);
  }
  struct scene_view *view;
  server->draws.size = 0;
  wl_list_for_each(view, &server->stack, link) {
    if (!layout_view(server, view)) {
      server->failed = 1;
      wl_display_terminate(server->display);
      return;
    }
  }
  cull_covered(server);
  capture_sync(server);
  if (server->sync_focus) server->sync_focus(server->seat);
  // Input and output membership follow every applied commit. Only the
  // final visible state in this dispatch needs an output buffer.
  if (!server->batch_frames) return render(server);
  if (server->render_idle) return;
  struct wl_event_loop *loop = wl_display_get_event_loop(server->display);
  server->render_idle = wl_event_loop_add_idle(loop, render, server);
  if (!server->render_idle) {
    server->failed = 1;
    wl_display_terminate(server->display);
  }
}

static void reset_role(struct surface *surface) {
  popup_close_children(surface);
  window_unparent(surface);
  wl_array_release(&surface->serials);
  wl_array_init(&surface->serials);
  surface->phase = INITIAL;
  surface->pending_window = surface->window = (struct window_state){0};
  surface->restore = (struct rediwm_snap){0};
  surface->fullscreen_head = NULL;
  surface->maximized = surface->fullscreen = surface->minimized = false;
  if (surface->map_id) desktop_windows_changed(surface->server);
  surface->map_id = surface->last_active = 0;
  free(surface->title);
  surface->title = NULL;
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

static uint32_t callback_head(struct surface *surface) {
  if ((!surface->root && !surface->cursor_commit) || wl_list_empty(&surface->committed_frames)) return 0;
  // Preserve callback order if a window moves between controllers.
  if (!wl_list_empty(&surface->submitted_frames)) return 0;
  return 1u << pacing_head(&surface->visual);
}

// Snapshot callbacks with the buffer. Updates arriving while a flip is
// outstanding must neither complete early nor starve the previous frame.
void submit_frames(struct server *server, unsigned head) {
  uint32_t bit = 1u << head;
  server->frame_pending &= ~bit;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!(callback_head(surface) & bit)) continue;
    surface->submitted_head = head;
    append_list(&surface->submitted_frames, &surface->committed_frames);
  }
}

void complete_frames(struct server *server, unsigned head, bool presented) {
  uint32_t time = frame_time_ms();
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (surface->submitted_head != head || wl_list_empty(&surface->submitted_frames)) continue;
    if (presented) finish_frames(&surface->submitted_frames, true, time);
    else {
      // Retry the interrupted flip before any newer callback on resume.
      wl_list_insert_list(&surface->committed_frames, &surface->submitted_frames);
      wl_list_init(&surface->submitted_frames);
    }
  }
}

void frame_ready(struct server *server) {
  server->frame_pending = 0;
  uint32_t time = frame_time_ms();
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (callback_head(surface)) finish_frames(&surface->committed_frames, true, time);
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
  if (!server->publish || server->failed || server->render_idle) return;
  struct surface *surface;
  uint32_t heads = 0;
  wl_list_for_each(surface, &server->surfaces, link) heads |= callback_head(surface);
  if (!(heads & ~server->frame_pending)) return;
  server->frame_pending |= heads;
  if (!server->request_frame(server)) {
    server->failed = 1;
    wl_display_terminate(server->display);
  }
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
  if (surface->popup.resource && !surface->popup.parent && !surface->committed)
    return wl_resource_post_error(surface->shell, XDG_WM_BASE_ERROR_INVALID_POPUP_PARENT, "missing popup parent");
  if (!layer_commit(surface)) return;
  surface->committed = true;
  if (surface->role && !surface->top && !surface->popup.resource)
    return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_NOT_CONSTRUCTED, "missing role");
#ifdef REDIWM_NATIVE_GPU
  if (!timeline_validate(surface)) return;
#endif
  const struct size_limits *limits = &surface->pending_window.limits;
  if (surface->top && ((limits->max_width && limits->max_width < limits->min_width) ||
                       (limits->max_height && limits->max_height < limits->min_height)))
    return wl_resource_post_error(surface->top, XDG_TOPLEVEL_ERROR_INVALID_SIZE, "inconsistent size constraints");
  bool dirty = surface->attached || surface->geometry_dirty;
  if (surface->attached) {
    if (surface->pending && surface->role && surface->phase != ACKED)
      return wl_resource_post_error(surface->role, XDG_SURFACE_ERROR_UNCONFIGURED_BUFFER, "configure first");
    pixman_image_t *image = NULL;
    if (surface->pending) {
#ifdef REDIWM_NATIVE_GPU
      if (dma_resource(surface->pending)) {
        image = dma_acquire(client, surface);
      } else
#endif
      {
        image = snapshot(client, surface->pending);
        if (image) wl_buffer_send_release(surface->pending);
      }
      if (!image) return;
    } else if ((surface->top || surface->popup.resource) && surface->latest) {
      popup_detach(surface);
      reset_role(surface);
    }
    if (surface->latest) pixman_image_unref(surface->latest);
    surface->latest = image;
  } else if ((surface->top || surface->popup.parent) && surface->phase == INITIAL) {
    window_configure(surface);
  }
  tree_commit(surface, dirty);
  clear_pending(surface);
}

// On disconnect libwayland may destroy the three resources in any order.
void resource_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (resource == surface->base) {
#ifdef REDIWM_NATIVE_XWAYLAND
    if (surface->xwayland) xwm_forget(surface);
#endif
    if (surface->fifo) wl_resource_set_user_data(surface->fifo, NULL);
    if (surface->commit_timer) wl_resource_set_user_data(surface->commit_timer, NULL);
    if (surface->fractional) wl_resource_set_user_data(surface->fractional, NULL);
    color_forget(surface);
    layer_forget(surface);
    lock_forget(surface);
    if (surface->server->drag_icon == surface) surface->server->drag_icon = NULL;
    if (surface->alpha_modifier) wl_resource_set_user_data(surface->alpha_modifier, NULL);
    if (surface->visual.mask) pixman_image_unref(surface->visual.mask);
    surface->visual.mask = NULL;
    if (surface->viewport) wl_resource_set_user_data(surface->viewport, NULL);
    surface->viewport = NULL;
    surface->base = NULL;
    clear_pending(surface);
    discard_frames(&surface->frames);
    discard_frames(&surface->committed_frames);
    discard_frames(&surface->submitted_frames);
    tree_destroy(surface);
  }
  if (resource == surface->popup.resource) {
    if (surface->popup.dismiss) wl_event_source_remove(surface->popup.dismiss);
    tree_cancel(surface);
    popup_detach(surface);
    surface->popup = (struct popup){0};
  }
  if (resource == surface->top) {
    if (surface->dialog) wl_resource_set_user_data(surface->dialog, NULL);
    surface->dialog = NULL;
    surface->modal = false;
    tree_cancel(surface);
    surface->top = NULL;
  }
  if (resource == surface->role) {
    surface->role = NULL;
    surface->shell = NULL;
  }
  unmap(surface);
  if (!surface->base && !surface->role && !surface->top && !surface->popup.resource) {
    wl_list_remove(&surface->link);
    rediwm_node_destroy(&surface->tree->node);
    pixman_region32_fini(&surface->input);
    pixman_region32_fini(&surface->pending_input);
    free(surface);
  }
}

struct wl_resource *create_version(struct wl_client *client, uint32_t id, uint32_t version,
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
  if ((resource == surface->base && surface->role) || (resource == surface->role && (surface->top || surface->popup.resource)))
    return wl_client_post_implementation_error(client, "destroy role objects first");
  wl_resource_destroy(resource);
}

// Derive damage from the committed images, independently of client hints.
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

static void get_toplevel(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface->constructed)
    return wl_resource_post_error(resource, XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
  surface->top = create_version(client, id, wl_resource_get_version(resource),
                                 &xdg_toplevel_interface, &window_requests, surface, resource_gone);
  surface->constructed = true;
}

static void pong(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {}

static void get_role(struct wl_client *client, struct wl_resource *resource,
                     uint32_t id, struct wl_resource *base) {
  static const struct xdg_surface_interface requests = {
      .destroy = destroy_surface, .get_toplevel = get_toplevel, .get_popup = get_popup,
      .set_window_geometry = window_geometry, .ack_configure = window_ack};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->layer_role || surface->xwayland || surface->role || surface->lock_role || surface->cursor_role || surface->drag_role || surface->was_child || surface->visual.buffer->image || surface->pending)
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
      .destroy = destroy_shell, .get_xdg_surface = get_role, .create_positioner = create_positioner, .pong = pong};
  create_version(client, id, version, &xdg_wm_base_interface, &requests, data, NULL);
}

static int stop(int signal_number, void *data) {
  wl_display_terminate(data);
  return 0;
}

void desktop_session_failed(void *data) {
  struct server *server = data;
  server->failed = 1;
  wl_display_terminate(server->display);
}

void ready(struct server *server) {
  if (server->awaiting_x11) return;
  const struct desktop_host *host = server->desktop_input;
  if (host && host->session_ready) {
    if (!host->session_ready(host->context)) desktop_session_failed(server);
    return;
  }
  printf("ready %s\n", server->socket);
  fflush(stdout);
}

int run_server(const char *socket, const struct native_output *backend) {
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
  struct server server = {.socket = socket, .backend = backend, .publish = backend ? NULL : publish};
  snprintf(server.path, sizeof server.path, "%s.argb", socket);
  snprintf(server.temporary, sizeof server.temporary, "%s.tmp", socket);
  if (!backend && !lstat(server.path, &info)) return 1;
  wl_array_init(&server.draws);
  wl_array_init(&server.draw_history);
  wl_list_init(&server.captures);
  wl_list_init(&server.surfaces);
  wl_list_init(&server.popups);
  wl_list_init(&server.stack);
  wl_list_init(&server.transactions);
  wl_list_init(&server.output_bindings);
  server.display = wl_display_create();
  if (!server.display) return 1;
  struct wl_event_loop *loop = wl_display_get_event_loop(server.display);
  struct wl_event_source *term = wl_event_loop_add_signal(loop, SIGTERM, stop, server.display);
  struct wl_event_source *interrupt = wl_event_loop_add_signal(loop, SIGINT, stop, server.display);
  if (!backend) {
    server.request_frame = request_tick;
    server.frame_timer = wl_event_loop_add_timer(loop, headless_tick, &server);
  }
  server.scene = rediwm_scene_create(NULL, &server);
  if (server.scene) server.scene->buffer_damaged = image_changed;
  const struct output_mode initial = {.width = WIDTH, .height = HEIGHT};
  if (!server.scene || (!backend && !server.frame_timer) || !term || !interrupt || wl_display_init_shm(server.display) ||
      (!backend && !init_presentation(&server, CLOCK_MONOTONIC)) ||
      !scale_init(&server) || !color_init(&server) || !layer_init(&server) || !init_dialogs(&server) || !init_viewporter(&server) || !init_subcompositor(&server) || !init_pixels(&server) ||
      !output_layout(&server, &initial, 1) ||
      !wl_global_create(server.display, &wl_compositor_interface, 4, &server, bind_compositor) ||
      !wl_global_create(server.display, &xdg_wm_base_interface, 6, &server, bind_shell) ||
      wl_display_add_socket(server.display, socket)) {
    fprintf(stderr, "cannot initialize native output\n");
    server.failed = 1;
  } else {
#ifdef REDIWM_NATIVE_GLES
    server.graphics = gles_start(&server);
#elif defined(REDIWM_NATIVE_VULKAN)
    server.graphics = vulkan_start(&server);
#endif
    if (backend) {
      if (!backend->start(&server)) {
        fprintf(stderr, "cannot start %s output\n", backend->model);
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
    if (backend) backend->finish(&server);
    else unlink(server.path);
#ifdef REDIWM_NATIVE_GLES
    gles_finish(server.graphics);
#elif defined(REDIWM_NATIVE_VULKAN)
    vulkan_finish(server.graphics);
#endif
  }
  if (server.render_idle) wl_event_source_remove(server.render_idle);
  if (server.pacing_timer) wl_event_source_remove(server.pacing_timer);
  if (server.frame_timer) wl_event_source_remove(server.frame_timer);
  if (interrupt) wl_event_source_remove(interrupt);
  if (term) wl_event_source_remove(term);
  rediwm_scene_destroy(server.scene);
  wl_array_release(&server.draws);
  wl_array_release(&server.draw_history);
  wl_display_destroy(server.display);
  if (server.output) pixman_image_unref(server.output);
  return server.failed;
}

int run_headless(const char *socket) {
  return run_server(socket, NULL);
}
