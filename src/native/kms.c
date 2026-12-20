// Scanout on an inherited descriptor or a libseat device.
// Never replace an active CRTC.
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <libseat.h>
#include <libudev.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <drm_fourcc.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include "desktop.h"
#include "direct_input.h"
#include "kms_connectors.h"
#ifdef REDIWM_NATIVE_GPU
#include "kms_gpu.h"
#include "kms_hdr.h"
#endif
#include "seat.h"
#include "presentation-protocol-server.h"

struct scanout {
  uint32_t handle, pitch, fb;
  uint64_t size;
  uint8_t *pixels;
  pixman_image_t *target;
  struct cursor_stamp cursor;
};

struct controller {
  struct kms *kms;
  unsigned index;
  struct kms_path path;
  struct scanout buffers[2];
  struct kms_gpu *gpu;
  struct kms_hdr *hdr;
  struct hdr_limits limits;
  bool gpu_front, gpu_pending, bypass, disabled, hardware_cursor;
  pixman_image_t *previous, *rotated;
  pixman_transform_t to_device;
  struct rediwm_snap repair, pending_damage;
  unsigned front;
  bool enabled, pending, dirty;
  struct wl_list feedback;
  uint64_t sequence, lock_epoch, covered_epoch, capture_ticket, barrier_serial;
};

struct kms {
  struct server *server;
  const struct desktop_host *host;
  struct wl_event_source *events, *seat_events, *hotplug, *reprobe;
  struct udev_monitor *monitor;
  struct libseat *session;
  struct direct_input *input;
  const char *path;
  int device_id;
  bool requested, started, cpu_stale;
  int fd;
  struct controller outputs[MAX_HEADS];
  unsigned count;
};

static bool allocate(struct controller *output, struct scanout *buffer) {
  struct kms *kms = output->kms;
  uint32_t width = output->path.mode.width, height = output->path.mode.height;
  if (drmModeCreateDumbBuffer(kms->fd, width, height, 32, 0, &buffer->handle, &buffer->pitch, &buffer->size))
    return false;
  if (buffer->pitch < width * 4 || buffer->size < (uint64_t)height * buffer->pitch || buffer->size > SIZE_MAX)
    return false;
  uint64_t offset;
  if (drmModeMapDumbBuffer(kms->fd, buffer->handle, &offset)) return false;
  void *pixels = mmap(NULL, buffer->size, PROT_READ | PROT_WRITE, MAP_SHARED, kms->fd, offset);
  if (pixels == MAP_FAILED) return false;
  buffer->pixels = pixels;
  buffer->target = pixman_image_create_bits(PIXMAN_x8r8g8b8, width, height, pixels, buffer->pitch);
  if (!buffer->target) return false;
  uint32_t handles[4] = {buffer->handle}, pitches[4] = {buffer->pitch}, offsets[4] = {0};
  return !drmModeAddFB2(kms->fd, width, height, DRM_FORMAT_XRGB8888, handles, pitches, offsets, &buffer->fb, 0);
}

static void discard(struct kms *kms, struct scanout *buffer) {
  if (buffer->fb) drmModeRmFB(kms->fd, buffer->fb);
  if (buffer->target) pixman_image_unref(buffer->target);
  if (buffer->pixels) munmap(buffer->pixels, buffer->size);
  if (buffer->handle) drmModeDestroyDumbBuffer(kms->fd, buffer->handle);
}

static bool paint_cursor(struct server *server, unsigned head, struct surface *window, pixman_image_t *target) {
  struct kms *kms = server->backend->data;
  struct direct_cursor cursor = direct_input_cursor(kms->input, &server->heads[head], window);
  return direct_cursor_paint(&cursor, target);
}

static bool same_cursor(struct cursor_stamp previous, struct cursor_stamp next) {
  struct rediwm_snap old = previous.position, current = next.position;
  return previous.revision == next.revision && old.x == current.x && old.y == current.y &&
         old.width == current.width && old.height == current.height;
}

// Keep the desktop and its capture upright. The rotated source aliases
// the same CPU pixels, with the inverse matrix used to map damage.
static bool prepare_image(struct controller *output, struct rediwm_snap box) {
  output->previous = pixman_image_create_bits(PIXMAN_a8r8g8b8, box.width, box.height, NULL, 0);
  if (!output->previous) return false;
  const struct output_mode *mode = &output->path.mode;
  if (!mode->transform) return true;
  pixman_transform_t matrix;
  struct rediwm_source_box view = {0, 0, mode->width, mode->height};
  if (!pixel_mapping(mode->transform, box.width, box.height, view, mode->width, mode->height, &matrix, NULL) ||
      !pixman_transform_invert(&output->to_device, &matrix)) return false;
  output->rotated = pixman_image_create_bits(PIXMAN_a8r8g8b8, box.width, box.height,
      pixman_image_get_data(output->previous), pixman_image_get_stride(output->previous));
  return output->rotated && pixman_image_set_transform(output->rotated, &matrix);
}

static void update_image(struct controller *output, struct rediwm_snap area) {
  struct server *server = output->kms->server;
  struct rediwm_snap box = server->heads[output->index].pixels;
  if (area.width && area.height)
    pixman_image_composite32(PIXMAN_OP_SRC, server->output, NULL, output->previous,
                             box.x + area.x, box.y + area.y, 0, 0,
                             area.x, area.y, area.width, area.height);
}

static void copy_area(struct controller *output, pixman_image_t *target, struct rediwm_snap area) {
  if (!area.width || !area.height) return;
  pixman_image_t *source = output->previous;
  if (output->rotated) {
    source = output->rotated;
    // Cursor rectangles can extend outside this head. Clip before
    // narrowing to Pixman's signed 16-bit bounds.
    int right = area.x + area.width, bottom = area.y + area.height;
    int w = pixman_image_get_width(source), h = pixman_image_get_height(source);
    pixman_box16_t box = {area.x < 0 ? 0 : area.x, area.y < 0 ? 0 : area.y,
                          right > w ? w : right, bottom > h ? h : bottom};
    if (!pixman_transform_bounds(&output->to_device, &box)) {
      area = (struct rediwm_snap){0, 0, pixman_image_get_width(target), pixman_image_get_height(target)};
    } else {
      area = (struct rediwm_snap){box.x1, box.y1, box.x2 - box.x1, box.y2 - box.y1};
    }
  }
  pixman_image_composite32(PIXMAN_OP_SRC, source, NULL, target, area.x, area.y, 0, 0,
                           area.x, area.y, area.width, area.height);
}

static bool prepare_scanout(struct controller *output, struct scanout *buffer,
                            const struct direct_cursor *cursor, struct rediwm_snap damage) {
  struct rediwm_snap box = output->kms->server->heads[output->index].pixels;
  update_image(output, damage);
  if (output->rotated && !direct_cursor_paint(cursor, output->previous)) return false;
  if (damage.width == box.width && damage.height == box.height) {
    copy_area(output, buffer->target, damage);
  } else if (output->repair.width == box.width && output->repair.height == box.height) {
    copy_area(output, buffer->target, output->repair);
  } else {
    // The other slot missed the last update and still contains its own
    // old cursor, including any clipped edges.
    copy_area(output, buffer->target, output->repair);
    copy_area(output, buffer->target, buffer->cursor.position);
    copy_area(output, buffer->target, damage);
    if (output->rotated) copy_area(output, buffer->target, cursor->stamp.position);
  }
  if (output->rotated) {
    // The next comparison must see the cursor-free desktop.
    update_image(output, cursor->stamp.position);
  } else if (!direct_cursor_paint(cursor, buffer->target)) return false;
  buffer->cursor = cursor->stamp;
  output->repair = damage;
  return true;
}

#ifdef REDIWM_NATIVE_GPU
static bool use_gpu(struct controller *output) {
  return output->gpu && !output->disabled && (output->hdr || !output->kms->server->locker);
}

static bool render_direct(struct server *server) {
  struct kms *kms = server->backend->data;
  bool direct = kms->count && kms->fd >= 0;
  for (unsigned i = 0; i < kms->count; i++)
    if (!use_gpu(&kms->outputs[i]) || capture_requested(server, i)) direct = false;
  if (kms->cpu_stale && !direct) server->damage = full_frame(server);
  kms->cpu_stale = direct;
  return direct;
}

static bool submit_fb(struct controller *output, uint32_t fb) {
  if (!fb) return false;
  if (output->hdr) {
    if (!kms_hdr_submit(output->hdr, fb, output->enabled ? output : NULL)) return false;
    color_output_hdr(&output->kms->server->heads[output->index], output->limits.white, output->limits.peak);
    return true;
  }
  struct kms_path *path = &output->path;
  int fd = output->kms->fd;
  if (!output->enabled)
    return !drmModeSetCrtc(fd, path->crtc, fb, 0, 0, &path->connector, 1, &path->timing);
  return !drmModePageFlip(fd, path->crtc, fb, DRM_MODE_PAGE_FLIP_EVENT, output);
}

static bool try_gpu(struct controller *output, const struct direct_cursor *cursor) {
  struct server *server = output->kms->server;
  unsigned slot = 1 - output->front;
  bool hardware = !output->hdr && kms_cursor_update(output->gpu, cursor);
  if (!hardware && !kms_cursor_hide(output->gpu)) {
    server->failed = 1;
    return false;
  }
  output->hardware_cursor = hardware;
  if (hardware && output->enabled && !capture_requested(server, output->index)) {
    uint32_t client = kms_client_frame(output->gpu, slot);
    if (submit_fb(output, client)) {
      output->bypass = true;
      return true;
    }
    kms_gpu_release(output->gpu, slot);
  }
  uint32_t fb = kms_gpu_frame(output->gpu, slot, hardware ? NULL : cursor);
  if (submit_fb(output, fb)) return true;
  output->disabled = true;
  if (output->hdr && !output->enabled) {
    kms_hdr_destroy(output->hdr);
    output->hdr = NULL;
  }
  if (output->kms->cpu_stale) {
    server->damage = full_frame(server);
    software_frame(server);
    output->kms->cpu_stale = false;
  }
  return false;
}
#endif

static bool submit_output(struct controller *output) {
  struct kms *kms = output->kms;
  struct server *server = kms->server;
  struct kms_path *path = &output->path;
  const struct output_head *head = &server->heads[output->index];
  struct rediwm_snap box = head->pixels;
  struct scanout *buffer = &output->buffers[1 - output->front];
  struct direct_cursor cursor = direct_input_cursor(kms->input, head, NULL);
  struct rediwm_snap damage = {0, 0, box.width, box.height};
  if (output->enabled) {
    if (!sample_feedback(server, &output->feedback, output->index)) return false;
    if (output->gpu_front || kms->cpu_stale) damage = output->pending_damage;
    else damage = output_damage(pixman_image_get_data(output->previous), server->output, box, output->pending_damage);
    output->pending_damage = (struct rediwm_snap){0};
    uint64_t epoch = lock_ticket(server);
    if (!damage.width && wl_list_empty(&output->feedback) && !(server->frame_pending & (1u << output->index)) &&
        (!epoch || epoch == output->covered_epoch) && !pacing_ticket(server, output->index) &&
        !capture_requested(server, output->index)) {
      struct cursor_stamp *previous = &output->buffers[output->front].cursor;
      if (same_cursor(*previous, cursor.stamp)) return true;
#ifdef REDIWM_NATIVE_GPU
      // Moving a hardware cursor does not consume a primary-plane slot.
      if (output->gpu_front && output->hardware_cursor && use_gpu(output) &&
          kms_cursor_update(output->gpu, &cursor)) {
        *previous = cursor.stamp;
        return true;
      }
#endif
    }
  }

  output->bypass = false;
#ifdef REDIWM_NATIVE_GPU
  output->gpu_pending = use_gpu(output) && try_gpu(output, &cursor);
  if (server->failed) return false;
  if (!output->gpu_pending && !kms_cursor_hide(output->gpu)) return false;
#endif
  if (output->gpu_pending) {
    buffer->cursor = cursor.stamp;
  } else {
    // Neither CPU slot tracks damage while GPU buffers are on screen.
    if (output->gpu_front) damage = (struct rediwm_snap){0, 0, box.width, box.height};
    if (!prepare_scanout(output, buffer, &cursor, damage)) return false;
#ifdef REDIWM_NATIVE_GPU
    if (output->hdr && output->enabled) {
      if (!kms_hdr_restore(output->hdr, buffer->fb, output)) return false;
      color_output_hdr(&server->heads[output->index], 0, 0);
      kms_hdr_destroy(output->hdr);
      output->hdr = NULL;
    } else
#endif
    if (!output->enabled) {
      if (drmModeSetCrtc(kms->fd, path->crtc, buffer->fb, 0, 0, &path->connector, 1, &path->timing)) return false;
    } else if (drmModePageFlip(kms->fd, path->crtc, buffer->fb, DRM_MODE_PAGE_FLIP_EVENT, output)) {
      discard_samples(&output->feedback, false);
      return false;
    }
  }
  if (!output->enabled) {
    output->pending_damage = (struct rediwm_snap){0};
    output->gpu_front = output->gpu_pending;
    output->front = 1 - output->front;
    output->enabled = true;
    return true;
  }
  submit_frames(server, output->index);
  output->capture_ticket = capture_submit(server, output->index);
  output->lock_epoch = lock_ticket(server);
  output->barrier_serial = pacing_ticket(server, output->index);
  output->pending = true;
  return true;
}

// A busy controller keeps its two buffers untouched. Coalesce its missed
// updates into the latest scene while the other controllers keep running.
static bool submit(struct kms *kms) {
  if (kms->fd < 0) return true;
  for (unsigned i = 0; i < kms->count; i++) {
    struct controller *output = &kms->outputs[i];
    if (output->pending || !output->dirty) continue;
    output->dirty = false;
    if (!submit_output(output)) return false;
  }
  return true;
}

static bool publish(struct server *server) {
  struct kms *kms = server->backend->data;
  for (unsigned i = 0; i < kms->count; i++) {
    struct controller *output = &kms->outputs[i];
    damage_include(&output->pending_damage, damage_local(server->heads[i].pixels, server->damage));
    // Cursor and protocol obligations can still require a clean head.
    output->dirty = true;
  }
  return submit(kms);
}

static bool request_frame(struct server *server) {
  struct kms *kms = server->backend->data;
  for (unsigned i = 0; i < kms->count; i++) {
    struct controller *output = &kms->outputs[i];
    if (server->frame_pending & (1u << i)) output->dirty = true;
  }
  return submit(kms);
}

static void confirm_coverage(struct controller *output) {
  struct kms *kms = output->kms;
  uint64_t epoch = output->lock_epoch;
  if (!epoch || epoch != lock_ticket(kms->server)) return;
  output->covered_epoch = epoch;
  for (unsigned i = 0; i < kms->count; i++)
    if (kms->outputs[i].covered_epoch != epoch) return;
  lock_presented(kms->server, epoch);
}

static void flipped(int fd, unsigned sequence, unsigned seconds, unsigned usec, void *data) {
  struct controller *output = data;
  struct kms *kms = output->kms;
  if (fd != kms->fd || !output->pending) return;
  struct server *server = kms->server;
  output->front = 1 - output->front;
  output->pending = false;
  output->gpu_front = output->gpu_pending;
#ifdef REDIWM_NATIVE_GPU
  kms_gpu_release(output->gpu, 1 - output->front);
#endif
  output->sequence += (uint32_t)(sequence - (uint32_t)output->sequence);
  int rate = output->path.mode.refresh_mhz;
  uint32_t interval = rate ? 1000000000000ULL / rate : 0;
  presented(server, &output->feedback, 0, seconds, usec * 1000, interval, output->sequence >> 32,
            sequence, WP_PRESENTATION_FEEDBACK_KIND_VSYNC |
            (output->bypass ? WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY : 0));
  capture_presented(server, output->capture_ticket, 0, seconds, usec * 1000);
  confirm_coverage(output);
  pacing_latched(server, output->index, output->barrier_serial);
  complete_frames(server, output->index, true);
}

static int dispatch(int fd, uint32_t mask, void *data) {
  struct kms *kms = data;
  if (fd != kms->fd || !kms->events) return 0;
  drmEventContext context = {.version = 2, .page_flip_handler = flipped};
  if ((mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) || drmHandleEvent(fd, &context) ||
      (!kms->server->render_idle && !submit(kms))) {
    kms->server->failed = 1;
    wl_display_terminate(kms->server->display);
  } else schedule_callbacks(kms->server);
  return 0;
}

static bool enable_output(struct kms *kms) {
  struct server *server = kms->server;
  if (fcntl(kms->fd, F_SETFD, FD_CLOEXEC) < 0) return false;
  struct kms_path paths[MAX_HEADS];
  int found = kms_discover(kms->fd, true, kms->host, paths);
  if (!found && kms->started && kms->session) {
    output_layout(server, NULL, 0);
    lock_presented(server, lock_ticket(server));
    repaint(server);
    return true;
  }
  if (found <= 0) {
    fprintf(stderr, "KMS needs connected outputs with compatible inactive CRTCs\n");
    return false;
  }
  unsigned count = (unsigned)found;
  uint64_t monotonic = 0;
  if (drmGetCap(kms->fd, DRM_CAP_TIMESTAMP_MONOTONIC, &monotonic) || !monotonic ||
      (!kms->started && !init_presentation(server, CLOCK_MONOTONIC))) return false;
  struct output_mode modes[MAX_HEADS];
  for (unsigned i = 0; i < count; i++) {
    struct controller *output = &kms->outputs[i];
    *output = (struct controller){.kms = kms, .index = i, .path = paths[i]};
    wl_list_init(&output->feedback);
    modes[i] = paths[i].mode;
  }
  kms->count = count;
  if (!output_layout(server, modes, count)) return false;
  for (unsigned i = 0; i < count; i++) {
    struct controller *output = &kms->outputs[i];
#ifdef REDIWM_NATIVE_GPU
    output->hdr = kms_hdr_create(kms->fd, &output->path, &output->limits);
    output->path.hdr_white = output->hdr ? output->limits.white : 0;
    output->gpu = kms_gpu_create(server, kms->fd, &output->path, i);
    if (!output->gpu && output->hdr) {
      kms_hdr_destroy(output->hdr);
      output->hdr = NULL;
      output->path.hdr_white = 0;
      output->gpu = kms_gpu_create(server, kms->fd, &output->path, i);
    }
    server->render_direct = render_direct;
#endif
    if (!prepare_image(output, server->heads[i].pixels) ||
        !allocate(output, &output->buffers[0]) || !allocate(output, &output->buffers[1])) return false;
  }
  kms->events = wl_event_loop_add_fd(wl_display_get_event_loop(server->display), kms->fd,
                                      WL_EVENT_READABLE, dispatch, kms);
  if (!kms->events || (!kms->started && !seat_init(server))) return false;
  server->publish = publish;
  server->request_frame = request_frame;
  if (!desktop_configure(server, kms->host)) return false;
  if (kms->started) output_resized(server);
  if (kms->session) {
    kms->input = direct_input_start(server, kms->session);
    if (!kms->input) return false;
  }
  if (server->render_idle) {
    wl_event_source_remove(server->render_idle);
    server->render_idle = NULL;
  }
  server->capture_suspended = false;
  server->batch_frames = false;
  repaint(server);
  if (server->failed || !kms->outputs[0].enabled) return false;
  // The first frame used synchronous modesets on all heads. Subsequent
  // coverage is confirmed by the last pending page flip instead.
  lock_presented(server, lock_ticket(server));
  server->batch_frames = true;
  if (!kms->started) {
    kms->started = true;
    ready(server);
  } else {
    // The synchronous modeset may already have armed callback flips.
    for (unsigned i = 0; i < count; i++)
      if (!kms->outputs[i].pending) kms->outputs[i].dirty = true;
    if (!submit(kms)) return false;
  }
  return true;
}

static void disable_output(struct kms *kms) {
  if (kms->fd < 0) return;
  kms->server->capture_suspended = true;
  desktop_stop_capture(kms->server);
  direct_input_stop(kms->input);
  kms->input = NULL;
  if (kms->events) wl_event_source_remove(kms->events);
  kms->events = NULL;
  for (unsigned i = 0; i < kms->count; i++) {
    struct controller *output = &kms->outputs[i];
    complete_frames(kms->server, i, false);
    discard_samples(&output->feedback, false);
#ifdef REDIWM_NATIVE_GPU
    if (output->hdr) {
      if (output->enabled && !kms_hdr_restore(output->hdr, 0, NULL)) kms->server->failed = 1;
      if (output->enabled) color_output_hdr(&kms->server->heads[i], 0, 0);
      kms_hdr_destroy(output->hdr);
      output->hdr = NULL;
      continue;
    }
#endif
    if (output->enabled && drmModeSetCrtc(kms->fd, output->path.crtc, 0, 0, 0, NULL, 0, NULL))
      kms->server->failed = 1;
  }
  while (kms->count) {
    struct controller *output = &kms->outputs[--kms->count];
#ifdef REDIWM_NATIVE_GPU
    kms_gpu_destroy(output->gpu);
#endif
    if (output->rotated) pixman_image_unref(output->rotated);
    if (output->previous) pixman_image_unref(output->previous);
    discard(kms, &output->buffers[1]);
    discard(kms, &output->buffers[0]);
  }
  kms->server->frame_pending = 0;
  if (kms->session && kms->device_id >= 0) {
    if (libseat_close_device(kms->session, kms->device_id) < 0) kms->server->failed = 1;
    kms->device_id = -1;
  }
  close(kms->fd);
  kms->fd = -1;
}

static void enable_seat(struct libseat *session, void *data) {
  struct kms *kms = data;
  (void)session;
  kms->requested = true;
}

static void disable_seat(struct libseat *session, void *data) {
  struct kms *kms = data;
  kms->requested = false;
  disable_output(kms);
  if (libseat_disable_seat(session) < 0) kms->server->failed = 1;
}

static bool open_card(struct kms *kms) {
  if (!kms->requested || kms->fd >= 0) return true;
  kms->device_id = libseat_open_device(kms->session, kms->path, &kms->fd);
  if (kms->device_id < 0) {
    kms->fd = -1;
    return false;
  }
  return enable_output(kms);
}

static int seat_event(int fd, uint32_t mask, void *data) {
  struct kms *kms = data;
  if (fd != libseat_get_fd(kms->session) || (mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) ||
      libseat_dispatch(kms->session, 0) < 0 || kms->server->failed || !open_card(kms)) {
    kms->server->failed = 1;
    wl_display_terminate(kms->server->display);
  }
  return 0;
}

static bool unchanged(struct kms *kms, const struct kms_path *paths, unsigned count) {
  if (count != kms->count) return false;
  for (unsigned i = 0; i < count; i++) {
    const struct kms_path *before = &kms->outputs[i].path;
    if (before->connector != paths[i].connector || before->crtc != paths[i].crtc ||
        before->mode.width != paths[i].mode.width || before->mode.height != paths[i].mode.height ||
        before->mode.refresh_mhz != paths[i].mode.refresh_mhz || before->mode.scale != paths[i].mode.scale ||
        before->mode.transform != paths[i].mode.transform || before->mode.positioned != paths[i].mode.positioned ||
        before->mode.x != paths[i].mode.x || before->mode.y != paths[i].mode.y ||
        strcmp(before->mode.name, paths[i].mode.name)) return false;
  }
  return true;
}

static int reprobe(void *data) {
  struct kms *kms = data;
  if (!kms->requested || kms->fd < 0) return 0;
  // Probe without changing the active controllers. Reacquire a fresh
  // descriptor only when the layout actually changes, so outstanding
  // events from the previous configuration cannot target the new one.
  struct kms_path paths[MAX_HEADS];
  int count = kms_discover(kms->fd, false, kms->host, paths);
  if (count >= 0 && unchanged(kms, paths, (unsigned)count)) return 0;
  disable_output(kms);
  if (kms->server->failed || !open_card(kms)) {
    kms->server->failed = 1;
    wl_display_terminate(kms->server->display);
  }
  return 0;
}

static int changed(int fd, uint32_t mask, void *data) {
  struct kms *kms = data;
  if (fd == udev_monitor_get_fd(kms->monitor) && !(mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP))) {
    struct udev_device *device = udev_monitor_receive_device(kms->monitor);
    if (!device) return 0;
    const char *path = udev_device_get_devnode(device);
    const char *hotplug = udev_device_get_property_value(device, "HOTPLUG");
    bool ours = path && !strcmp(path, kms->path) && hotplug && !strcmp(hotplug, "1");
    udev_device_unref(device);
    enum { SETTLE_MS = 100 };
    if (!ours || wl_event_source_timer_update(kms->reprobe, SETTLE_MS) == 0) return 0;
  }
  kms->server->failed = 1;
  wl_display_terminate(kms->server->display);
  return 0;
}

static bool watch_connectors(struct kms *kms) {
  struct udev *udev = udev_new();
  if (!udev) return false;
  kms->monitor = udev_monitor_new_from_netlink(udev, "udev");
  udev_unref(udev);
  if (!kms->monitor || udev_monitor_filter_add_match_subsystem_devtype(kms->monitor, "drm", NULL) < 0 ||
      udev_monitor_enable_receiving(kms->monitor) < 0) return false;
  struct wl_event_loop *loop = wl_display_get_event_loop(kms->server->display);
  kms->reprobe = wl_event_loop_add_timer(loop, reprobe, kms);
  kms->hotplug = wl_event_loop_add_fd(loop, udev_monitor_get_fd(kms->monitor), WL_EVENT_READABLE, changed, kms);
  return kms->hotplug && kms->reprobe;
}

static bool start(struct server *server) {
  static const struct libseat_seat_listener listener = {
    .enable_seat = enable_seat, .disable_seat = disable_seat};
  struct kms *kms = server->backend->data;
  kms->server = server;
  if (!kms->path) return enable_output(kms);
  kms->session = libseat_open_seat(&listener, kms);
  if (!kms->session) return false;
  int fd = libseat_get_fd(kms->session);
  if (fd < 0) return false;
  kms->seat_events = wl_event_loop_add_fd(wl_display_get_event_loop(server->display),
                                           fd, WL_EVENT_READABLE, seat_event, kms);
  return kms->seat_events && watch_connectors(kms) && libseat_dispatch(kms->session, 0) >= 0 &&
         !server->failed && open_card(kms);
}

static void finish(struct server *server) {
  struct kms *kms = server->backend->data;
  if (kms->seat_events) wl_event_source_remove(kms->seat_events);
  if (kms->reprobe) wl_event_source_remove(kms->reprobe);
  if (kms->hotplug) wl_event_source_remove(kms->hotplug);
  if (kms->monitor) udev_monitor_unref(kms->monitor);
  disable_output(kms);
  if (kms->session && libseat_close_seat(kms->session) < 0) server->failed = 1;
  seat_finish(server->seat);
}

int run_kms(int fd, const char *path, const char *socket, const struct desktop_host *host) {
  if ((!path && fd < 3) || (path && (fd != -1 || !*path)) || getenv("WAYLAND_SOCKET")) return 2;
  struct kms kms = {.fd = fd, .path = path, .host = host, .device_id = -1};
  const struct native_output backend = {.model = "KMS", .description = "RediWM KMS output",
                                        .data = &kms, .start = start, .finish = finish,
                                        .paint_cursor = paint_cursor};
  int result = run_server(socket, &backend);
  if (kms.fd >= 0) close(kms.fd);
  return result;
}
