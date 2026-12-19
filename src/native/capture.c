// SHM image-copy sessions. Stage the exact submission in
// compositor memory. Publish to the client only on presentation and
// after checking source lifetime and the lock guard again.
#include <stdlib.h>
#include <string.h>
#include <wayland-server-protocol.h>
#include "server.h"
#include "desktop.h"
#include "capture-source-server.h"
#include "capture-copy-server.h"

struct source {
  struct server *server;
  uint64_t epoch, window;
  struct output_head *head;
};

struct session {
  struct source source;
  struct wl_list link;
  struct wl_resource *resource, *frame, *buffer;
  struct wl_listener buffer_destroyed;
  int width, height;
  bool active, requested, done, paint_cursor;
  pixman_image_t *image;
  uint64_t ticket;
};

static bool allowed(const struct server *server) {
  return server->publish && server->desktop_input && !server->locker && !server->capture_suspended;
}

static struct surface *window(const struct source *source) {
  struct surface *surface;
  wl_list_for_each(surface, &source->server->surfaces, link)
    if (surface->map_id == source->window && is_window(surface) && surface->root == surface) return surface;
  return NULL;
}

static bool geometry(const struct source *source, struct rediwm_snap *box, unsigned *index) {
  if (!source->server || !allowed(source->server) || source->epoch != source->server->capture_epoch) return false;
  if (source->window) {
    struct surface *surface = window(source);
    if (!surface) return false;
    *index = surface->visual.primary;
    *box = window_bounds(surface);
  } else {
    if (!source->head || !source->head->global) return false;
    *index = source->head->index;
    *box = source->head->pixels;
  }
  return box->width > 0 && box->height > 0 && box->width <= MAX_SIDE && box->height <= MAX_SIDE;
}

static uint32_t format(struct session *session) {
  return session->source.window ? WL_SHM_FORMAT_ARGB8888 : WL_SHM_FORMAT_XRGB8888;
}

static void clear_image(struct session *session) {
  if (session->image) pixman_image_unref(session->image);
  session->image = NULL;
  session->ticket = 0;
}

static void detach(struct session *session) {
  if (session->buffer) wl_list_remove(&session->buffer_destroyed.link);
  session->buffer = NULL;
}

static void failed(struct session *session, uint32_t reason) {
  if (!session->requested || session->done) return;
  ext_image_copy_capture_frame_v1_send_failed(session->frame, reason);
  session->done = true;
  clear_image(session);
  detach(session);
}

static void stop(struct session *session) {
  if (!session->active) return;
  session->active = false;
  wl_list_remove(&session->link);
  failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED);
  if (session->resource) ext_image_copy_capture_session_v1_send_stopped(session->resource);
  if (session->source.server->publish) desktop_changed(session->source.server);
}

bool desktop_capturing(void *data) {
  struct server *server = data;
  return !wl_list_empty(&server->captures);
}

void desktop_stop_capture(void *data) {
  struct server *server = data;
  server->capture_epoch++;
  struct session *session, *next;
  wl_list_for_each_safe(session, next, &server->captures, link) stop(session);
}

static void constraints(struct session *session, struct rediwm_snap box) {
  session->width = box.width;
  session->height = box.height;
  if (!session->resource) return;
  ext_image_copy_capture_session_v1_send_buffer_size(session->resource, box.width, box.height);
  ext_image_copy_capture_session_v1_send_shm_format(session->resource, format(session));
  ext_image_copy_capture_session_v1_send_done(session->resource);
}

void capture_sync(struct server *server) {
  struct session *session, *next;
  wl_list_for_each_safe(session, next, &server->captures, link) {
    struct rediwm_snap box;
    unsigned index;
    if (!geometry(&session->source, &box, &index)) stop(session);
    else if (box.width != session->width || box.height != session->height) {
      constraints(session, box);
      failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
    }
  }
}

static bool pending(struct session *session) {
  return session->requested && !session->done && !session->ticket;
}

bool capture_requested(struct server *server, unsigned head) {
  struct session *session;
  wl_list_for_each(session, &server->captures, link) {
    struct rediwm_snap box;
    unsigned index;
    if (pending(session) && geometry(&session->source, &box, &index) && index == head) return true;
  }
  return false;
}

uint64_t capture_submit(struct server *server, unsigned head) {
  if (!allowed(server)) return 0;
  uint64_t ticket = 0;
  struct session *session;
  wl_list_for_each(session, &server->captures, link) {
    if (!pending(session)) continue;
    struct rediwm_snap box;
    unsigned index;
    if (!geometry(&session->source, &box, &index) || index != head) continue;
    session->image = pixman_image_create_bits(PIXMAN_a8r8g8b8, box.width, box.height, NULL, 0);
    if (!session->image) {
      failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
      continue;
    }
    struct surface *target = session->source.window ? window(&session->source) : NULL;
    if (session->source.window) {
      if (!target || !compose_window(target, session->image, box)) {
        failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
        continue;
      }
    } else {
      pixman_image_composite32(PIXMAN_OP_SRC, server->output, NULL, session->image,
                               box.x, box.y, 0, 0, 0, 0, box.width, box.height);
    }
    if (session->paint_cursor && !server->backend->paint_cursor(server, head, target, session->image)) {
      failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
      continue;
    }
    if (!ticket) ticket = ++server->capture_ticket;
    session->ticket = ticket;
  }
  return ticket;
}

void capture_discarded(struct server *server, uint64_t ticket) {
  if (!ticket) return;
  bool retry = false;
  struct session *session;
  wl_list_for_each(session, &server->captures, link) {
    if (session->ticket != ticket) continue;
    clear_image(session);
    retry = true;
  }
  if (retry && allowed(server)) repaint(server);
}

static bool valid_buffer(struct session *session) {
  struct wl_shm_buffer *buffer = session->buffer ? wl_shm_buffer_get(session->buffer) : NULL;
  return buffer && wl_shm_buffer_get_width(buffer) == session->width &&
      wl_shm_buffer_get_height(buffer) == session->height && wl_shm_buffer_get_format(buffer) == format(session) &&
      wl_shm_buffer_get_stride(buffer) >= session->width * 4;
}

void capture_presented(struct server *server, uint64_t ticket, uint32_t hi, uint32_t lo, uint32_t ns) {
  if (!ticket || !allowed(server)) return;
  capture_sync(server);
  struct session *session;
  wl_list_for_each(session, &server->captures, link) {
    if (session->ticket != ticket) continue;
    if (!valid_buffer(session)) {
      failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
      continue;
    }
    struct wl_shm_buffer *buffer = wl_shm_buffer_get(session->buffer);
    wl_shm_buffer_begin_access(buffer);
    uint8_t *out = wl_shm_buffer_get_data(buffer);
    const uint8_t *pixels = (const uint8_t *)pixman_image_get_data(session->image);
    for (int y = 0; y < session->height; y++)
      memcpy(out + (size_t)y * wl_shm_buffer_get_stride(buffer),
             pixels + (size_t)y * pixman_image_get_stride(session->image), session->width * 4);
    wl_shm_buffer_end_access(buffer);
    struct wl_resource *frame = session->frame;
    ext_image_copy_capture_frame_v1_send_transform(frame, WL_OUTPUT_TRANSFORM_NORMAL);
    ext_image_copy_capture_frame_v1_send_damage(frame, 0, 0, session->width, session->height);
    ext_image_copy_capture_frame_v1_send_presentation_time(frame, hi, lo, ns);
    ext_image_copy_capture_frame_v1_send_ready(frame);
    session->done = true;
    clear_image(session);
    detach(session);
  }
}

static void buffer_gone(struct wl_listener *listener, void *data) {
  struct session *session = wl_container_of(listener, session, buffer_destroyed);
  detach(session);
  failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN);
}

static void retire(struct session *session) {
  if (session->frame || session->resource) return;
  stop(session);
  free(session);
}

static void frame_gone(struct wl_resource *frame) {
  struct session *session = wl_resource_get_user_data(frame);
  detach(session);
  clear_image(session);
  session->frame = NULL;
  session->requested = session->done = false;
  retire(session);
}

static struct session *editable(struct wl_resource *frame) {
  struct session *session = wl_resource_get_user_data(frame);
  if (!session->requested) return session;
  wl_resource_post_error(frame, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_ALREADY_CAPTURED, "capture already requested");
  return NULL;
}

static void attach(struct wl_client *client, struct wl_resource *frame, struct wl_resource *buffer) {
  struct session *session = editable(frame);
  if (!session) return;
  detach(session);
  session->buffer = buffer;
  session->buffer_destroyed.notify = buffer_gone;
  wl_resource_add_destroy_listener(buffer, &session->buffer_destroyed);
}

static void damage(struct wl_client *client, struct wl_resource *frame, int32_t x, int32_t y,
                   int32_t width, int32_t height) {
  if (!editable(frame)) return;
  if (x < 0 || y < 0 || width <= 0 || height <= 0)
    wl_resource_post_error(frame, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_INVALID_BUFFER_DAMAGE, "invalid damage");
}

static void capture(struct wl_client *client, struct wl_resource *frame) {
  struct session *session = editable(frame);
  if (!session) return;
  if (!session->buffer)
    return wl_resource_post_error(frame, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_ERROR_NO_BUFFER, "missing capture buffer");
  session->requested = true;
  if (!session->active || !allowed(session->source.server))
    return failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED);
  if (!valid_buffer(session))
    return failed(session, EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS);
  repaint(session->source.server);
}

static void create_frame(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct ext_image_copy_capture_frame_v1_interface requests = {
    .destroy = destroy_request, .attach_buffer = attach, .damage_buffer = damage, .capture = capture};
  struct session *session = wl_resource_get_user_data(resource);
  if (session->frame)
    return wl_resource_post_error(resource, EXT_IMAGE_COPY_CAPTURE_SESSION_V1_ERROR_DUPLICATE_FRAME, "outstanding frame");
  session->frame = create_resource(client, id, &ext_image_copy_capture_frame_v1_interface, &requests, session, frame_gone);
}

static void session_gone(struct wl_resource *resource) {
  struct session *session = wl_resource_get_user_data(resource);
  session->resource = NULL;
  retire(session);
}

static void new_session(struct wl_client *client, uint32_t id, const struct source *source, bool paint_cursor) {
  static const struct ext_image_copy_capture_session_v1_interface requests = {
    .destroy = destroy_request, .create_frame = create_frame};
  struct session *session = calloc(1, sizeof *session);
  if (!session) return wl_client_post_no_memory(client);
  session->resource = create_resource(client, id, &ext_image_copy_capture_session_v1_interface, &requests,
                                      session, session_gone);
  if (!session->resource) return free(session);
  struct rediwm_snap box;
  unsigned index;
  if (!source || !geometry(source, &box, &index)) return ext_image_copy_capture_session_v1_send_stopped(session->resource);
  // A nested parent can own the theme cursor without exposing its pixels.
  const struct native_output *backend = source->server->backend;
  if (paint_cursor && (!backend || !backend->paint_cursor))
    return ext_image_copy_capture_session_v1_send_stopped(session->resource);
  session->paint_cursor = paint_cursor;
  session->source = *source;
  session->active = true;
  wl_list_insert(&source->server->captures, &session->link);
  constraints(session, box);
  desktop_changed(source->server);
}

static void create_session(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                           struct wl_resource *resource, uint32_t options) {
  if (options & ~EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS)
    return wl_resource_post_error(manager, EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_ERROR_INVALID_OPTION, "invalid option");
  new_session(client, id, wl_resource_get_user_data(resource), options != 0);
}

static void cursor_session(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  if (wl_resource_get_user_data(resource))
    return wl_resource_post_error(resource, EXT_IMAGE_COPY_CAPTURE_CURSOR_SESSION_V1_ERROR_DUPLICATE_SESSION,
                                  "duplicate cursor session");
  wl_resource_set_user_data(resource, resource);
  new_session(client, id, NULL, false);
}

static void create_cursor(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                          struct wl_resource *source, struct wl_resource *pointer) {
  static const struct ext_image_copy_capture_cursor_session_v1_interface requests = {
    .destroy = destroy_request, .get_capture_session = cursor_session};
  create_resource(client, id, &ext_image_copy_capture_cursor_session_v1_interface, &requests, NULL, NULL);
}

static void source_gone(struct wl_resource *resource) {
  free(wl_resource_get_user_data(resource));
}

static void new_source(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                       struct output_head *head, uint64_t window_id) {
  static const struct ext_image_capture_source_v1_interface requests = {.destroy = destroy_request};
  struct server *server = wl_resource_get_user_data(manager);
  struct source *source = calloc(1, sizeof *source);
  if (!source) return wl_client_post_no_memory(client);
  *source = (struct source){.server = server, .epoch = server->capture_epoch, .head = head, .window = window_id};
  if (!create_resource(client, id, &ext_image_capture_source_v1_interface, &requests, source, source_gone)) free(source);
}

static void output_source(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *output) {
  new_source(client, manager, id, wl_resource_get_user_data(output), 0);
}

static void window_source(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *handle) {
  new_source(client, manager, id, NULL, foreign_handle_id(handle));
}

static void bind_output(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_output_image_capture_source_manager_v1_interface requests = {
    .destroy = destroy_request, .create_source = output_source};
  create_resource(client, id, &ext_output_image_capture_source_manager_v1_interface, &requests, data, NULL);
}

static void bind_window(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_foreign_toplevel_image_capture_source_manager_v1_interface requests = {
    .destroy = destroy_request, .create_source = window_source};
  create_resource(client, id, &ext_foreign_toplevel_image_capture_source_manager_v1_interface, &requests, data, NULL);
}

static void bind_copy(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_image_copy_capture_manager_v1_interface requests = {
    .destroy = destroy_request, .create_session = create_session, .create_pointer_cursor_session = create_cursor};
  create_resource(client, id, &ext_image_copy_capture_manager_v1_interface, &requests, data, NULL);
}

bool capture_init(struct server *server) {
  if (!server->presentation_available) return true;
  return wl_global_create(server->display, &ext_output_image_capture_source_manager_v1_interface, 1, server, bind_output) &&
         wl_global_create(server->display, &ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1, server, bind_window) &&
         wl_global_create(server->display, &ext_image_copy_capture_manager_v1_interface, 1, server, bind_copy);
}
