// Parent client objects live on the child server's single event loop.
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include "seat.h"
#ifdef REDIWM_NATIVE_GPU
#include "dmabuf.h"
#include "nested_dma.h"
#endif
#include "desktop.h"
#include "xdg-client.h"
#include "fractional-scale-client.h"
#include "viewporter-client.h"
#include "presentation-protocol-client.h"

struct slot {
  struct wl_buffer *buffer;
  struct rediwm_snap repair;
  void *pixels;
  size_t bytes;
  int width, height;
  bool busy;
};

struct nested {
  const char *parent;
  const struct desktop_host *host;
  struct seat *seat;
  struct server *server;
  struct wp_presentation *presentation;
  struct wl_list batches;
  struct wl_display *display;
  struct wl_event_source *source;
  struct wl_registry *registry;
  struct wl_callback *sync, *frame;
  struct wl_compositor *compositor;
  struct wl_shm *shm;
  struct wp_viewporter *viewporter;
  struct wp_viewport *viewport;
  struct wp_fractional_scale_manager_v1 *scales;
  struct wp_fractional_scale_v1 *scale;
  uint32_t preferred;
  bool layout_changed;
  struct xdg_wm_base *shell;
  struct wl_surface *surface, *cursor_surface;
  struct xdg_surface *role;
  struct xdg_toplevel *top;
  struct slot slots[2], *submitted;
  struct nested_dma *dma;
  struct wl_buffer *direct, *queued;
  bool redraw;
  bool gpu_current;
  int width, height;
  bool configured, dirty, closed, deferred, rendering_tick;
};

static void discard(struct slot *slot) {
  if (slot->buffer) wl_buffer_destroy(slot->buffer);
  if (slot->pixels) munmap(slot->pixels, slot->bytes);
  *slot = (struct slot){0};
}

static void released(void *data, struct wl_buffer *buffer) {
  struct slot *slot = data;
  slot->busy = false;
}

static bool allocate(struct slot *slot, struct wl_shm *shm, int width, int height, uint32_t format) {
  static const struct wl_buffer_listener listener = {.release = released};
  discard(slot);
  int stride = width * 4, bytes = stride * height;
  char path[] = ".native-shm-XXXXXX";
  int fd = mkstemp(path);
  if (fd < 0) return false;
  if (unlink(path) || ftruncate(fd, bytes)) {
    close(fd);
    return false;
  }
  void *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  struct wl_shm_pool *pool = pixels == MAP_FAILED ? NULL : wl_shm_create_pool(shm, fd, bytes);
  close(fd);
  if (!pool) {
    if (pixels != MAP_FAILED) munmap(pixels, bytes);
    return false;
  }
  slot->pixels = pixels;
  slot->bytes = bytes;
  slot->repair = (struct rediwm_snap){0, 0, width, height};
  slot->width = width;
  slot->height = height;
  slot->buffer = wl_shm_pool_create_buffer(pool, 0, width, height, stride, format);
  wl_shm_pool_destroy(pool);
  return slot->buffer && wl_buffer_add_listener(slot->buffer, &listener, slot) == 0;
}

static bool flush(struct nested *nested) {
  uint32_t mask = WL_EVENT_READABLE;
  if (wl_display_flush(nested->display) < 0) {
    if (errno != EAGAIN) return false;
    mask |= WL_EVENT_WRITABLE;
  }
  return wl_event_source_fd_update(nested->source, mask) == 0;
}

// Keep picking and focus current on every motion. Only the latest layout
// needs rendering when the parent can take another interactive frame.
static bool interactive(struct nested *nested) {
  return nested->seat->grab.target || nested->seat->transfer || nested->seat->desktop_grab;
}

static bool defer_render(struct server *server) {
  struct nested *nested = server->backend->data;
  if (server->gpu_pending) {
    nested->redraw = true;
    return true;
  }
  nested->deferred = nested->frame && interactive(nested) && !nested->layout_changed &&
      !server->locker && !capture_requested(server, 0) && !pacing_ticket(server, 0);
  return nested->deferred;
}

static void parent_tick(void *data, struct wl_callback *callback, uint32_t time) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  wl_callback_destroy(callback);
  nested->frame = NULL;
  // Motion can queue a new render before every parent tick. Complete
  // only callbacks that traveled with the previous submission, even if
  // another render is already waiting, then collect the new batch.
  complete_frames(server, 0, true);
  server->frame_pending = 0;
  if (nested->deferred && !nested->closed) {
    nested->deferred = false;
    nested->rendering_tick = true;
    repaint(server);
    return;
  }
  if (!nested->dirty && !nested->closed) schedule_callbacks(server);
}

static bool arm_frame(struct server *server) {
  struct nested *nested = server->backend->data;
  static const struct wl_callback_listener listener = {.done = parent_tick};
  nested->frame = wl_surface_frame(nested->surface);
  if (!nested->frame || wl_callback_add_listener(nested->frame, &listener, server)) return false;
  submit_frames(server, 0);
  return true;
}

static bool request_frame(struct server *server) {
  struct nested *nested = server->backend->data;
  if (!nested->configured || nested->dirty || nested->closed || nested->frame || server->gpu_pending) return true;
  nested->rendering_tick = false;
  if (!arm_frame(server)) return false;
  wl_surface_commit(nested->surface);
  return flush(nested);
}

struct submission {
  struct server *server;
  struct wl_list link, feedback;
  struct wp_presentation_feedback *parent;
  uint64_t lock_epoch, capture_ticket, barrier_serial;
};

static void finish_submission(struct submission *submission) {
  struct nested *nested = submission->server->backend->data;
  discard_samples(&submission->feedback, nested->dirty);
  if (submission->parent) wp_presentation_feedback_destroy(submission->parent);
  wl_list_remove(&submission->link);
  free(submission);
}

static void sync_output(void *data, struct wp_presentation_feedback *feedback, struct wl_output *output) {
  // Child clients have their own wl_output bindings.
}

static void parent_presented(void *data, struct wp_presentation_feedback *feedback,
                             uint32_t seconds_hi, uint32_t seconds_lo, uint32_t ns,
                             uint32_t refresh, uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
  struct submission *submission = data;
  capture_presented(submission->server, submission->capture_ticket, seconds_hi, seconds_lo, ns);
  lock_presented(submission->server, submission->lock_epoch);
  pacing_latched(submission->server, 0, submission->barrier_serial);
  presented(submission->server, &submission->feedback, seconds_hi, seconds_lo, ns,
            refresh, seq_hi, seq_lo, flags & ~WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY);
  finish_submission(submission);
}

static void parent_discarded(void *data, struct wp_presentation_feedback *feedback) {
  struct submission *submission = data;
  struct server *server = submission->server;
  capture_discarded(server, submission->capture_ticket);
  bool retry = submission->lock_epoch && submission->lock_epoch == lock_ticket(server);
  finish_submission(submission);
  if (!retry) return;
  struct nested *nested = server->backend->data;
  struct submission *other;
  wl_list_for_each(other, &nested->batches, link)
    if (other->lock_epoch == lock_ticket(server)) return;
  repaint(server);
}

static bool submit_feedback(struct server *server) {
  static const struct wp_presentation_feedback_listener listener = {
    .sync_output = sync_output, .presented = parent_presented, .discarded = parent_discarded};
  struct nested *nested = server->backend->data;
  struct wl_list pending;
  if (!sample_feedback(server, &pending, 0)) return false;
  uint64_t ticket = capture_submit(server, 0);
  uint64_t serial = pacing_ticket(server, 0);
  if (wl_list_empty(&pending) && !lock_ticket(server) && !ticket && !serial) return true;
  struct submission *submission = calloc(1, sizeof *submission);
  if (!submission) {
    discard_samples(&pending, false);
    return false;
  }
  submission->server = server;
  submission->capture_ticket = ticket;
  submission->barrier_serial = serial;
  submission->lock_epoch = lock_ticket(server);
  wl_list_init(&submission->feedback);
  wl_list_insert_list(&submission->feedback, &pending);
  wl_list_insert(&nested->batches, &submission->link);
  submission->parent = wp_presentation_feedback(nested->presentation, nested->surface);
  if (!submission->parent ||
      wp_presentation_feedback_add_listener(submission->parent, &listener, submission) < 0) {
    finish_submission(submission);
    return false;
  }
  return true;
}

static bool pending_feedback(struct server *server) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (!wl_list_empty(&surface->feedback)) return true;
  return false;
}

static void publish_buffer(struct server *server) {
  struct nested *nested = server->backend->data;
  wl_surface_commit(nested->surface);
  // A deferred render used this parent tick already. Waiting for another
  // one before waking the client would halve its animation rate.
  if (nested->rendering_tick) complete_frames(server, 0, true);
  nested->rendering_tick = false;
}

#ifdef REDIWM_NATIVE_GPU
// Some parent drivers sample a newly attached image before honoring
// implicit fences. Stage only one transaction and commit it on readiness.
// Continue dispatching input, layout changes and acquire points meanwhile.
static void gpu_ready(struct server *server) {
  struct nested *nested = server->backend->data;
  if (nested->closed || !nested->queued) return;
  if (server->locker || nested->layout_changed) {
    // Replace this pending attachment before committing a new size or
    // lock guard. The parent has never owned it.
    nested_dma_cancel(nested->dma, nested->queued);
    wl_surface_attach(nested->surface, NULL, 0, 0);
    nested->dirty = true;
    nested->redraw = true;
    server->full_repaint = true;
  } else publish_buffer(server);
  nested->queued = NULL;
  if (nested->redraw) {
    nested->redraw = false;
    repaint(server);
  } else schedule_callbacks(server);
  nested_flush(server);
}
#endif

static bool commit_buffer(struct server *server, struct wl_buffer *buffer, struct rediwm_snap damage) {
  struct nested *nested = server->backend->data;
  if ((server->frame_pending || interactive(nested)) && !nested->frame && !arm_frame(server)) return false;
  if (!submit_feedback(server)) return false;
  wl_surface_attach(nested->surface, buffer, 0, 0);
  if (nested->viewport && nested->layout_changed)
    wp_viewport_set_destination(nested->viewport, server->logical.width, server->logical.height);
  nested->layout_changed = false;
  if (wl_surface_get_version(nested->surface) >= WL_SURFACE_DAMAGE_BUFFER_SINCE_VERSION)
    wl_surface_damage_buffer(nested->surface, damage.x, damage.y, damage.width, damage.height);
  else if (server->heads[0].mode.scale == SCALE_UNIT)
    wl_surface_damage(nested->surface, damage.x, damage.y, damage.width, damage.height);
  else
    wl_surface_damage(nested->surface, 0, 0, server->logical.width, server->logical.height);
  if (server->gpu_pending) nested->queued = buffer;
  else publish_buffer(server);
  return true;
}

static bool needs_submission(struct server *server) {
  return lock_ticket(server) || capture_requested(server, 0) || pending_feedback(server) || pacing_ticket(server, 0);
}

#ifdef REDIWM_NATIVE_GPU
static bool render_direct(struct server *server) {
  struct nested *nested = server->backend->data;
  if (!nested->dma || !nested->configured || nested->closed) return false;
  if (!server->damage.width && !server->locker && !nested->layout_changed && !needs_submission(server))
    return nested->gpu_current;

  // A path switch invalidates the other path's retained pixels, including
  // on a capture request with no new scene damage.
  if (server->damage.width && !server->locker && !capture_requested(server, 0)) {
    struct rediwm_snap damage = server->damage;
    if (!nested->gpu_current || nested->layout_changed) server->damage = full_frame(server);
    nested->direct = nested_dma_draw(nested->dma, server);
    if (nested->direct) {
      // Repairing an entire new target does not change what the parent
      // already displays. Include any SHM updates still awaiting release.
      if (!nested->layout_changed && nested->submitted) {
        server->damage = damage;
        damage_include(&server->damage, nested->submitted->repair);
      }
      nested->submitted = NULL;
      nested->gpu_current = true;
      return true;
    }
    server->damage = damage;
  }
  if (nested->gpu_current) {
    server->damage = full_frame(server);
    nested->gpu_current = false;
  }
  return false;
}
#endif

static bool present(struct server *server) {
  struct nested *nested = server->backend->data;
  if (nested->closed || !nested->configured) return true;
  if (nested->queued) return flush(nested);
  nested->dirty = true;
  // Register callbacks on this submission. A second empty commit can
  // supersede the parent's pending presentation feedback.
  schedule_callbacks(server);
  if (nested->gpu_current) {
    nested->dirty = false;
    struct wl_buffer *buffer = nested->direct;
    nested->direct = NULL;
    if (buffer) {
      if (!commit_buffer(server, buffer, server->damage)) return false;
    } else {
      nested->rendering_tick = false;
      if (server->frame_pending && !request_frame(server)) return false;
    }
    return flush(nested);
  }
  int width = pixman_image_get_width(server->output);
  int height = pixman_image_get_height(server->output);
  const size_t count = sizeof nested->slots / sizeof *nested->slots;
  for (size_t i = 0; i < count; i++) {
    // Only update metadata while the parent owns a slot. A busy slot may
    // miss several frames even if the other slot is reused on every one.
    struct slot *slot = &nested->slots[i];
    if (nested->layout_changed || (server->damage.width == width && server->damage.height == height))
      slot->repair = full_frame(server);
    else damage_include(&slot->repair, server->damage);
  }
  for (size_t i = 0; i < count; i++) {
    // A released last submission already has the parent's pixels.
    // Reuse it first so only the exact visible difference needs copying.
    struct slot *slot = nested->submitted && !nested->submitted->busy ? nested->submitted : &nested->slots[i];
    if (slot->busy) continue;
    // Compare with the last parent commit, independent of the free slot.
    const struct slot *previous = nested->submitted;
    struct rediwm_snap damage = {0, 0, width, height};
    if (!nested->layout_changed && previous && previous->width == width && previous->height == height)
      damage = output_damage(previous->pixels, server->output, damage, previous->repair);
    if (slot == previous) slot->repair = damage;
    if (!damage.width) {
      // A feedback request still needs a presentation opportunity even
      // when the client attached a new buffer with identical pixels.
      if (!needs_submission(server)) {
        nested->rendering_tick = false;
        nested->submitted->repair = (struct rediwm_snap){0};
        nested->dirty = false;
        if (server->frame_pending && !request_frame(server)) return false;
        break;
      }
      damage = (struct rediwm_snap){0, 0, width, height};
    }
    if ((slot->width != width || slot->height != height) &&
        !allocate(slot, nested->shm, width, height, WL_SHM_FORMAT_XRGB8888)) return false;
    struct rediwm_snap repair = slot->repair;
    if (repair.width == width) {
      size_t offset = (size_t)repair.y * width * sizeof(uint32_t);
      memcpy((uint8_t *)slot->pixels + offset, (uint8_t *)pixman_image_get_data(server->output) + offset,
             (size_t)repair.height * width * sizeof(uint32_t));
    } else {
      for (int y = repair.y; y < repair.y + repair.height; y++) {
        int at = y * width + repair.x;
        memcpy((uint32_t *)slot->pixels + at, pixman_image_get_data(server->output) + at,
               repair.width * sizeof(uint32_t));
      }
    }
    slot->repair = (struct rediwm_snap){0};
    slot->busy = true;
    nested->dirty = false;
    nested->submitted = slot;
    if (!commit_buffer(server, slot->buffer, damage)) return false;
    break;
  }
  // Both busy: the Pixman image keeps the latest frame until release.
  return flush(nested);
}

static void fail(struct server *server) {
  fprintf(stderr, "nested Wayland output failed\n");
  server->failed = 1;
  wl_display_terminate(server->display);
}

void nested_flush(struct server *server) {
  if (!flush(server->backend->data)) fail(server);
}

void nested_cursor(struct cursor *cursor) {
  struct server *server = cursor->server;
  struct nested *nested = server->backend->data;
  if (!cursor->inside || !cursor->pointer || !server->publish) return;
  struct surface *surface = cursor->image;
  if (!surface || !surface->visual.buffer->image) {
    wl_pointer_set_cursor(cursor->pointer, cursor->parent_serial, NULL, 0, 0);
    return nested_flush(server);
  }
  int width, height;
  rediwm_buffer_size(surface->visual.buffer, &width, &height);
  if (width <= 0 || height <= 0 || width > MAX_SIDE || height > MAX_SIDE) return;
  if (!nested->cursor_surface) nested->cursor_surface = wl_compositor_create_surface(nested->compositor);
  if (!nested->cursor_surface) return fail(server);
  pixman_image_t *image = surface->visual.buffer->image;
#ifdef REDIWM_NATIVE_GPU
  if (!gpu_materialize(image)) return fail(server);
#endif
  // Each cursor commit has independent storage. Destroying the proxy
  // after commit never recycles its backing file while the parent reads.
  struct slot slot = {0};
  if (!allocate(&slot, nested->shm, width, height, WL_SHM_FORMAT_ARGB8888)) {
    discard(&slot);
    return fail(server);
  }
  pixman_image_t *target = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, slot.pixels, width * 4);
  if (!target) {
    discard(&slot);
    return fail(server);
  }
  pixman_image_composite32(PIXMAN_OP_SRC, image, surface->visual.mask, target,
                           0, 0, 0, 0, 0, 0, width, height);
  pixman_image_unref(target);
  wl_pointer_set_cursor(cursor->pointer, cursor->parent_serial, nested->cursor_surface, cursor->x, cursor->y);
  wl_surface_attach(nested->cursor_surface, slot.buffer, 0, 0);
  wl_surface_damage(nested->cursor_surface, 0, 0, width, height);
  wl_surface_commit(nested->cursor_surface);
  discard(&slot);
  nested_flush(server);
}

// The parent controls logical size. A viewport presents the denser image
// at that size without changing the surface coordinate system used by input.
static void resize(struct server *server, int width, int height) {
  struct nested *nested = server->backend->data;
  if (width > MAX_SIDE || height > MAX_SIDE) return fail(server);
  uint32_t scale = nested->preferred;
  uint32_t limit = MAX_SIDE * SCALE_UNIT / (width > height ? width : height);
  if (scale > limit) scale = limit;
  struct output_mode mode = {
    .width = (int)((width * scale + SCALE_UNIT / 2) / SCALE_UNIT),
    .height = (int)((height * scale + SCALE_UNIT / 2) / SCALE_UNIT),
    .scale = scale,
  };
  bool initial = !nested->configured;
  bool resized = width != server->logical.width || height != server->logical.height ||
                 scale != server->heads[0].mode.scale;
  if (resized && !output_layout(server, &mode, 1)) return fail(server);
  nested->layout_changed |= initial || resized;
  nested->configured = true;
  if (!desktop_configure(server, nested->host)) {
    fail(server);
    return;
  }
  if (resized) output_resized(server);
  if (initial && nested->host) seat_desktop_ready(nested->seat);
  repaint(server);
  if (initial && !server->failed) {
    server->batch_frames = true;
    ready(server);
  }
}

static void configure(void *data, struct xdg_surface *role, uint32_t serial) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  if (nested->closed || server->failed) return;
  xdg_surface_ack_configure(role, serial);
  resize(server, nested->width > 0 ? nested->width : server->logical.width,
         nested->height > 0 ? nested->height : server->logical.height);
}

static void preferred_scale(void *data, struct wp_fractional_scale_v1 *resource, uint32_t scale) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  if (nested->closed || server->failed) return;
  nested->preferred = scale < SCALE_UNIT ? SCALE_UNIT : scale;
  if (nested->configured) resize(server, server->logical.width, server->logical.height);
}

static void size(void *data, struct xdg_toplevel *top, int32_t width, int32_t height,
                 struct wl_array *states) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  nested->width = width;
  nested->height = height;
}

static void closed(void *data, struct xdg_toplevel *top) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  nested->closed = true;
  wl_display_terminate(server->display);
}

static void ping(void *data, struct xdg_wm_base *shell, uint32_t serial) {
  xdg_wm_base_pong(shell, serial);
}

static void clock_id(void *data, struct wp_presentation *presentation, uint32_t clock) {
  struct nested *nested = data;
  if (!init_presentation(nested->server, clock)) fail(nested->server);
}

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
  struct nested *nested = data;
  static const struct xdg_wm_base_listener listener = {.ping = ping};
  if (nested->host) nested->host->bind(nested->host->context, registry, name, interface, version);
#ifdef REDIWM_NATIVE_GPU
  if (!nested->dma && version >= 3 && !strcmp(interface, "zwp_linux_dmabuf_v1"))
    nested->dma = nested_dma_bind(registry, name);
#endif
  if (!nested->presentation && !strcmp(interface, "wp_presentation")) {
    static const struct wp_presentation_listener timing = {.clock_id = clock_id};
    nested->presentation = wl_registry_bind(registry, name, &wp_presentation_interface, version < 2 ? version : 2);
    if (nested->presentation) wp_presentation_add_listener(nested->presentation, &timing, nested);
  }
  pointer_bind(nested->seat, registry, name, interface);
  if (!strcmp(interface, "zwp_text_input_manager_v3")) text_bind_parent(nested->seat, registry, name);
  if (!strcmp(interface, "wp_cursor_shape_manager_v1")) cursor_bind(&nested->seat->cursor, registry, name);
  if (!strcmp(interface, "wl_seat")) seat_bind_parent(nested->seat, registry, name, version);
  if (!nested->compositor && !strcmp(interface, "wl_compositor"))
    nested->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, version < 4 ? version : 4);
  if (!nested->viewporter && !strcmp(interface, "wp_viewporter"))
    nested->viewporter = wl_registry_bind(registry, name, &wp_viewporter_interface, 1);
  if (!nested->scales && !strcmp(interface, "wp_fractional_scale_manager_v1"))
    nested->scales = wl_registry_bind(registry, name, &wp_fractional_scale_manager_v1_interface, 1);
  if (!nested->shm && !strcmp(interface, "wl_shm"))
    nested->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
  if (!nested->shell && !strcmp(interface, "xdg_wm_base")) {
    nested->shell = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
    if (nested->shell) xdg_wm_base_add_listener(nested->shell, &listener, NULL);
  }
}

static void removed(void *data, struct wl_registry *registry, uint32_t name) {
  struct nested *nested = data;
  seat_remove_parent(nested->seat, name);
}

static void create_window(void *data, struct wl_callback *sync, uint32_t serial) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  static const struct xdg_surface_listener role = {.configure = configure};
  static const struct xdg_toplevel_listener top = {.configure = size, .close = closed};
  wl_callback_destroy(sync);
  nested->sync = NULL;
  if (!nested->compositor || !nested->shm || !nested->shell) {
    fail(server);
    return;
  }
  nested->surface = wl_compositor_create_surface(nested->compositor);
  nested->seat->protocols.window = nested->surface;
  nested->seat->protocols.compositor = nested->compositor;
  if (!nested->surface) {
    fail(server);
    return;
  }
  nested->preferred = SCALE_UNIT;
  if (nested->viewporter && nested->scales) {
    static const struct wp_fractional_scale_v1_listener listener = {.preferred_scale = preferred_scale};
    nested->viewport = wp_viewporter_get_viewport(nested->viewporter, nested->surface);
    nested->scale = wp_fractional_scale_manager_v1_get_fractional_scale(nested->scales, nested->surface);
    if (!nested->viewport || !nested->scale ||
        wp_fractional_scale_v1_add_listener(nested->scale, &listener, server)) return fail(server);
  }
  if (nested->host) nested->host->attach(nested->host->context, nested->surface);
  nested->role = xdg_wm_base_get_xdg_surface(nested->shell, nested->surface);
  if (!nested->role) {
    fail(server);
    return;
  }
  nested->top = xdg_surface_get_toplevel(nested->role);
  if (!nested->top) {
    fail(server);
    return;
  }
  xdg_surface_add_listener(nested->role, &role, server);
  xdg_toplevel_add_listener(nested->top, &top, server);
  xdg_toplevel_set_title(nested->top, "RediWM Native");
  xdg_toplevel_set_app_id(nested->top, nested->host ? "rediwm-native-desktop" : "rediwm-native-nested");
  wl_surface_commit(nested->surface);
}

static int dispatch(int fd, uint32_t mask, void *data) {
  struct server *server = data;
  struct nested *nested = server->backend->data;
  if ((mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) ||
      ((mask & WL_EVENT_READABLE) && wl_display_dispatch(nested->display) < 0)) {
    fail(server);
  } else if (!server->failed && !nested->closed) {
    if (!(nested->dirty && !server->render_idle ? present(server) : flush(nested))) fail(server);
  }
  return 0;
}

static bool start(struct server *server) {
  struct nested *nested = server->backend->data;
  wl_list_init(&nested->batches);
  nested->server = server;
  server->publish = present;
  server->request_frame = request_frame;
  server->defer_render = defer_render;
#ifdef REDIWM_NATIVE_GPU
  server->render_direct = render_direct;
  server->gpu_ready = gpu_ready;
#endif
  bool initialized = seat_init(server);
  nested->seat = server->seat;
  if (!initialized) return false;
  // The server has changed into the validated private runtime directory.
  struct stat info;
  if (lstat(nested->parent, &info) || !S_ISSOCK(info.st_mode)) return false;
  nested->display = wl_display_connect(nested->parent);
  if (!nested->display) return false;
  nested->source = wl_event_loop_add_fd(wl_display_get_event_loop(server->display),
      wl_display_get_fd(nested->display), WL_EVENT_READABLE, dispatch, server);
  if (!nested->source) return false;
  static const struct wl_registry_listener registry = {.global = global, .global_remove = removed};
  static const struct wl_callback_listener listener = {.done = create_window};
  nested->registry = wl_display_get_registry(nested->display);
  nested->sync = wl_display_sync(nested->display);
  return nested->registry && nested->sync &&
      !wl_registry_add_listener(nested->registry, &registry, nested) &&
      !wl_callback_add_listener(nested->sync, &listener, server) && flush(nested);
}

static void finish(struct server *server) {
  struct nested *nested = server->backend->data;
  if (nested->source) wl_event_source_remove(nested->source);
  seat_finish(nested->seat);
  struct submission *submission, *next;
  wl_list_for_each_safe(submission, next, &nested->batches, link) finish_submission(submission);
  if (nested->presentation) wp_presentation_destroy(nested->presentation);
  if (nested->frame) wl_callback_destroy(nested->frame);
  if (nested->sync) wl_callback_destroy(nested->sync);
  if (nested->host) nested->host->unbind(nested->host->context);
  if (nested->top) xdg_toplevel_destroy(nested->top);
  if (nested->role) xdg_surface_destroy(nested->role);
  if (nested->scale) wp_fractional_scale_v1_destroy(nested->scale);
  if (nested->scales) wp_fractional_scale_manager_v1_destroy(nested->scales);
  if (nested->viewport) wp_viewport_destroy(nested->viewport);
  if (nested->viewporter) wp_viewporter_destroy(nested->viewporter);
  if (nested->cursor_surface) wl_surface_destroy(nested->cursor_surface);
  if (nested->surface) wl_surface_destroy(nested->surface);
  for (size_t i = 0; i < sizeof nested->slots / sizeof *nested->slots; i++)
    discard(&nested->slots[i]);
#ifdef REDIWM_NATIVE_GPU
  nested_dma_finish(nested->dma);
#endif
  if (nested->shell) xdg_wm_base_destroy(nested->shell);
  if (nested->shm) wl_shm_destroy(nested->shm);
  if (nested->compositor) wl_compositor_destroy(nested->compositor);
  if (nested->registry) wl_registry_destroy(nested->registry);
  if (nested->display) {
    wl_display_flush(nested->display);
    wl_display_disconnect(nested->display);
  }
}

int run_nested(const char *parent, const char *socket, const struct desktop_host *host) {
  if (!*parent || strchr(parent, '/') || !strcmp(parent, socket) || getenv("WAYLAND_SOCKET")) {
    fprintf(stderr, "require distinct parent and child socket basenames and unset WAYLAND_SOCKET\n");
    return 2;
  }
  struct nested nested = {.parent = parent, .host = host};
  const struct native_output backend = {.model = "Nested", .description = "RediWM virtual output",
                                        .data = &nested, .start = start, .finish = finish};
  return run_server(socket, &backend);
}
