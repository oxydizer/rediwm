// Single-output scanout on an inherited descriptor or a libseat device.
// Never replace an active CRTC.
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <libseat.h>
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
#include "seat.h"
#include "presentation-protocol-server.h"

struct scanout {
  uint32_t handle, pitch, fb;
  uint64_t size;
  uint8_t *pixels;
};

struct kms {
  struct server *server;
  const struct desktop_host *host;
  struct wl_event_source *events, *seat_events;
  struct libseat *session;
  struct direct_input *input;
  const char *path;
  int device_id;
  bool requested, started;
  int fd;
  uint32_t connector, crtc;
  drmModeModeInfo mode;
  struct scanout buffers[2];
  unsigned front;
  bool enabled, pending, dirty;
  struct wl_list feedback;
  uint64_t sequence;
};

static bool select_output(struct kms *kms) {
  drmModeRes *resources = drmModeGetResources(kms->fd);
  if (!resources) return false;
  drmModeConnector *connector = NULL;
  drmModeCrtc *crtc = NULL;
  bool ok = false;
  if (resources->count_connectors != 1 || resources->count_crtcs != 1) goto out;
  kms->connector = resources->connectors[0];
  kms->crtc = resources->crtcs[0];
  crtc = drmModeGetCrtc(kms->fd, kms->crtc);
  if (!crtc || crtc->mode_valid || crtc->buffer_id) goto out;
  connector = drmModeGetConnector(kms->fd, kms->connector);
  if (!connector || connector->connection != DRM_MODE_CONNECTED ||
      !(drmModeConnectorGetPossibleCrtcs(kms->fd, connector) & 1)) goto out;
  for (int i = 0; i < connector->count_modes; i++) {
    drmModeModeInfo mode = connector->modes[i];
    if (!mode.hdisplay || mode.hdisplay > MAX_SIDE || !mode.vdisplay || mode.vdisplay > MAX_SIDE ||
        !mode.clock || !mode.htotal || !mode.vtotal) continue;
    if (!ok || (mode.type & DRM_MODE_TYPE_PREFERRED)) kms->mode = mode;
    ok = true;
    if (mode.type & DRM_MODE_TYPE_PREFERRED) break;
  }
out:
  if (connector) drmModeFreeConnector(connector);
  if (crtc) drmModeFreeCrtc(crtc);
  drmModeFreeResources(resources);
  return ok;
}

static int refresh_mhz(const drmModeModeInfo *mode) {
  uint64_t numerator = (uint64_t)mode->clock * 1000000;
  uint64_t denominator = (uint64_t)mode->htotal * mode->vtotal;
  if (mode->flags & DRM_MODE_FLAG_INTERLACE) numerator *= 2;
  if (mode->flags & DRM_MODE_FLAG_DBLSCAN) denominator *= 2;
  if (mode->vscan > 1) denominator *= mode->vscan;
  uint64_t rate = (numerator + denominator / 2) / denominator;
  return rate <= INT32_MAX ? (int)rate : 0;
}

static bool allocate(struct kms *kms, struct scanout *buffer) {
  uint32_t width = kms->mode.hdisplay, height = kms->mode.vdisplay;
  if (drmModeCreateDumbBuffer(kms->fd, width, height, 32, 0, &buffer->handle, &buffer->pitch, &buffer->size))
    return false;
  if (buffer->pitch < width * 4 || buffer->size < (uint64_t)height * buffer->pitch || buffer->size > SIZE_MAX)
    return false;
  uint64_t offset;
  if (drmModeMapDumbBuffer(kms->fd, buffer->handle, &offset)) return false;
  void *pixels = mmap(NULL, buffer->size, PROT_READ | PROT_WRITE, MAP_SHARED, kms->fd, offset);
  if (pixels == MAP_FAILED) return false;
  buffer->pixels = pixels;
  uint32_t handles[4] = {buffer->handle}, pitches[4] = {buffer->pitch}, offsets[4] = {0};
  return !drmModeAddFB2(kms->fd, width, height, DRM_FORMAT_XRGB8888, handles, pitches, offsets, &buffer->fb, 0);
}

static void discard(struct kms *kms, struct scanout *buffer) {
  if (buffer->fb) drmModeRmFB(kms->fd, buffer->fb);
  if (buffer->pixels) munmap(buffer->pixels, buffer->size);
  if (buffer->handle) drmModeDestroyDumbBuffer(kms->fd, buffer->handle);
}

static bool submit(struct kms *kms) {
  if (kms->pending || kms->fd < 0) return true;
  struct server *server = kms->server;
  struct scanout *buffer = &kms->buffers[1 - kms->front];
  const uint8_t *pixels = (const uint8_t *)pixman_image_get_data(server->output);
  int stride = pixman_image_get_stride(server->output);
  for (int y = 0; y < kms->mode.vdisplay; y++)
    memcpy(buffer->pixels + (size_t)y * buffer->pitch, pixels + y * stride, kms->mode.hdisplay * 4);
  if (!direct_input_cursor(kms->input, buffer->pixels, buffer->pitch)) return false;
  kms->dirty = false;
  if (!kms->enabled) {
    if (drmModeSetCrtc(kms->fd, kms->crtc, buffer->fb, 0, 0, &kms->connector, 1, &kms->mode)) return false;
    kms->front = 1 - kms->front;
    kms->enabled = true;
    return true;
  }
  if (!sample_feedback(server, &kms->feedback)) return false;
  if (drmModePageFlip(kms->fd, kms->crtc, buffer->fb, DRM_MODE_PAGE_FLIP_EVENT, kms)) {
    discard_samples(&kms->feedback, false);
    return false;
  }
  kms->pending = true;
  return true;
}

static bool publish(struct server *server) {
  struct kms *kms = server->backend->data;
  kms->dirty = true;
  return submit(kms);
}

static bool request_frame(struct server *server) {
  struct kms *kms = server->backend->data;
  return kms->pending || submit(kms);
}

static void flipped(int fd, unsigned sequence, unsigned seconds, unsigned usec, void *data) {
  struct kms *kms = data;
  if (fd != kms->fd || !kms->pending) return;
  struct server *server = kms->server;
  kms->front = 1 - kms->front;
  kms->pending = false;
  kms->sequence += (uint32_t)(sequence - (uint32_t)kms->sequence);
  uint32_t interval = server->refresh_mhz ? 1000000000000ULL / server->refresh_mhz : 0;
  presented(server, &kms->feedback, 0, seconds, usec * 1000, interval, kms->sequence >> 32,
            sequence, WP_PRESENTATION_FEEDBACK_KIND_VSYNC);
  if (!server->render_idle && !kms->dirty) frame_ready(server);
}

static int dispatch(int fd, uint32_t mask, void *data) {
  struct kms *kms = data;
  if (fd != kms->fd || !kms->events) return 0;
  drmEventContext context = {.version = 2, .page_flip_handler = flipped};
  if ((mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) || drmHandleEvent(fd, &context) ||
      (kms->dirty && !kms->server->render_idle && !submit(kms))) {
    kms->server->failed = 1;
    wl_display_terminate(kms->server->display);
  }
  return 0;
}

static bool enable_output(struct kms *kms) {
  struct server *server = kms->server;
  if (fcntl(kms->fd, F_SETFD, FD_CLOEXEC) < 0) return false;
  if (!select_output(kms)) {
    fprintf(stderr, "KMS requires one connected output with one compatible inactive CRTC\n");
    return false;
  }
  uint64_t monotonic = 0;
  if (drmGetCap(kms->fd, DRM_CAP_TIMESTAMP_MONOTONIC, &monotonic) || !monotonic ||
      (!kms->started && !init_presentation(server, CLOCK_MONOTONIC))) return false;
  server->refresh_mhz = refresh_mhz(&kms->mode);
  pixman_image_t *output = pixman_image_create_bits(PIXMAN_a8r8g8b8, kms->mode.hdisplay, kms->mode.vdisplay, NULL, 0);
  if (!output) return false;
  pixman_image_unref(server->output);
  server->output = output;
  if (!allocate(kms, &kms->buffers[0]) || !allocate(kms, &kms->buffers[1])) return false;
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
  server->batch_frames = false;
  repaint(server);
  if (server->failed || !kms->enabled) return false;
  server->batch_frames = true;
  if (!kms->started) {
    kms->started = true;
    ready(server);
  } else if (!kms->pending && !submit(kms)) return false;
  return true;
}

static void disable_output(struct kms *kms) {
  if (kms->fd < 0) return;
  direct_input_stop(kms->input);
  kms->input = NULL;
  if (kms->events) wl_event_source_remove(kms->events);
  kms->events = NULL;
  discard_samples(&kms->feedback, false);
  if (kms->enabled && drmModeSetCrtc(kms->fd, kms->crtc, 0, 0, 0, NULL, 0, NULL))
    kms->server->failed = 1;
  discard(kms, &kms->buffers[1]);
  discard(kms, &kms->buffers[0]);
  memset(kms->buffers, 0, sizeof kms->buffers);
  kms->front = 0;
  kms->enabled = kms->pending = false;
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

static bool dispatch_session(struct kms *kms) {
  // Reopen after dispatch returns. The old descriptor can be revoked
  // during a seat switch and cannot be reused on the next enable.
  if (libseat_dispatch(kms->session, 0) < 0 || kms->server->failed) return false;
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
      !dispatch_session(kms)) {
    kms->server->failed = 1;
    wl_display_terminate(kms->server->display);
  }
  return 0;
}

static bool start(struct server *server) {
  static const struct libseat_seat_listener listener = {
    .enable_seat = enable_seat, .disable_seat = disable_seat};
  struct kms *kms = server->backend->data;
  kms->server = server;
  wl_list_init(&kms->feedback);
  if (!kms->path) return enable_output(kms);
  kms->session = libseat_open_seat(&listener, kms);
  if (!kms->session) return false;
  int fd = libseat_get_fd(kms->session);
  if (fd < 0) return false;
  kms->seat_events = wl_event_loop_add_fd(wl_display_get_event_loop(server->display),
                                           fd, WL_EVENT_READABLE, seat_event, kms);
  return kms->seat_events && dispatch_session(kms);
}

static void finish(struct server *server) {
  struct kms *kms = server->backend->data;
  if (kms->seat_events) wl_event_source_remove(kms->seat_events);
  disable_output(kms);
  if (kms->session && libseat_close_seat(kms->session) < 0) server->failed = 1;
  seat_finish(server->seat);
}

int run_kms(int fd, const char *path, const char *socket, const struct desktop_host *host) {
  if ((!path && fd < 3) || (path && (fd != -1 || !*path)) || getenv("WAYLAND_SOCKET")) return 2;
  struct kms kms = {.fd = fd, .path = path, .host = host, .device_id = -1};
  const struct native_output backend = {.model = "KMS", .description = "RediWM KMS output",
                                        .data = &kms, .start = start, .finish = finish};
  int result = run_server(socket, &backend);
  if (kms.fd >= 0) close(kms.fd);
  return result;
}
