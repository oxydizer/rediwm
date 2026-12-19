// Noninstalled single-connector DRM fixture. Only the socketpair passed
// by kms.py is a simulated card. Scanout storage is a private file.
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <drm_fourcc.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

enum { CRTC = 41, CONNECTOR = 59, WIDTH = 320, HEIGHT = 240, PITCH = WIDTH * 4 + 64,
       BUFFER_SIZE = PITCH * HEIGHT, SEGMENT = 1 << 20, FIRST_FB = 100 };
static int card = -1, storage;
static unsigned handles, live, registered, front, queued;
static void *cookie;
static const char *scenario;

static void event(const char *action, unsigned value) {
  char text[100];
  int count = snprintf(text, sizeof text, "%s %u", action, value);
  assert(send(card, text, count, MSG_NOSIGNAL) == count);
}

drmModeResPtr drmModeGetResources(int fd) {
  struct stat info;
  assert(fstat(fd, &info) == 0 && S_ISSOCK(info.st_mode));
  card = fd;
  storage = atoi(getenv("REDIWM_TEST_SCANOUT_FD"));
  scenario = getenv("REDIWM_TEST_KMS_CASE");
  drmModeResPtr result = calloc(1, sizeof *result);
  result->count_crtcs = result->count_connectors = 1;
  result->crtcs = malloc(sizeof(uint32_t));
  result->connectors = malloc(sizeof(uint32_t));
  *result->crtcs = CRTC;
  *result->connectors = CONNECTOR;
  return result;
}

drmModeCrtcPtr drmModeGetCrtc(int fd, uint32_t id) {
  assert(fd == card && id == CRTC);
  drmModeCrtcPtr crtc = calloc(1, sizeof *crtc);
  crtc->crtc_id = id;
  crtc->mode_valid = !strcmp(scenario, "active");
  return crtc;
}

drmModeConnectorPtr drmModeGetConnector(int fd, uint32_t id) {
  assert(fd == card && id == CONNECTOR);
  drmModeConnectorPtr connector = calloc(1, sizeof *connector);
  connector->connector_id = id;
  connector->connection = DRM_MODE_CONNECTED;
  connector->count_modes = 2;
  connector->modes = calloc(2, sizeof(drmModeModeInfo));
  connector->modes[0] = (drmModeModeInfo){.hdisplay = 640, .vdisplay = 480, .clock = 25175,
                                          .htotal = 800, .vtotal = 525};
  connector->modes[1] = (drmModeModeInfo){.hdisplay = WIDTH, .vdisplay = HEIGHT, .clock = 6000,
                                          .htotal = 400, .vtotal = 250, .type = DRM_MODE_TYPE_PREFERRED};
  return connector;
}

uint32_t drmModeConnectorGetPossibleCrtcs(int fd, const drmModeConnector *connector) {
  assert(fd == card && connector->connector_id == CONNECTOR);
  return 1;
}

int drmGetCap(int fd, uint64_t capability, uint64_t *value) {
  if (fd != card || capability != DRM_CAP_TIMESTAMP_MONOTONIC) return -EINVAL;
  *value = 1;
  return 0;
}

int drmModeCreateDumbBuffer(int fd, uint32_t w, uint32_t h, uint32_t bpp, uint32_t flags,
                            uint32_t *handle, uint32_t *pitch, uint64_t *size) {
  assert(fd == card && w == WIDTH && h == HEIGHT && bpp == 32 && !flags);
  *handle = ++handles;
  assert(handles <= 2);
  live |= 1u << handles;
  *pitch = PITCH;
  *size = BUFFER_SIZE;
  return 0;
}

int drmModeMapDumbBuffer(int fd, uint32_t handle, uint64_t *offset) {
  assert(fd == card && (live & (1u << handle)));
  *offset = (handle - 1) * SEGMENT;
  return 0;
}

void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
  static void *(*map)(void *, size_t, int, int, int, off_t);
  if (!map) map = dlsym(RTLD_NEXT, "mmap");
  if (card >= 0 && fd == card) {
    assert(length == BUFFER_SIZE && (offset == 0 || offset == SEGMENT));
    fd = storage;
  }
  return map(addr, length, prot, flags, fd, offset);
}

int drmModeAddFB2(int fd, uint32_t w, uint32_t h, uint32_t format, const uint32_t ids[4],
                  const uint32_t pitches[4], const uint32_t offsets[4], uint32_t *id, uint32_t flags) {
  assert(fd == card && w == WIDTH && h == HEIGHT && !offsets[0] && !flags);
  assert(format == DRM_FORMAT_XRGB8888 && pitches[0] == PITCH);
  if (!strcmp(scenario, "allocation") && ids[0] == 2) return -ENOMEM;
  registered |= 1u << ids[0];
  *id = FIRST_FB + ids[0];
  return 0;
}

int drmModeSetCrtc(int fd, uint32_t crtc, uint32_t fb, uint32_t x, uint32_t y,
                   uint32_t *connectors, int count, drmModeModeInfoPtr mode) {
  assert(fd == card && crtc == CRTC && !x && !y && strcmp(scenario, "active"));
  if (fb) {
    assert(count == 1 && *connectors == CONNECTOR && mode->hdisplay == WIDTH && !front);
    if (!strcmp(scenario, "modeset")) { errno = EINVAL; return -1; }
    front = fb - FIRST_FB;
    event("enabled", front);
  } else {
    assert(front && !count && !mode);
    queued = front = 0;
    event("disabled", 0);
  }
  return 0;
}

int drmModePageFlip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data) {
  assert(fd == card && crtc == CRTC && flags == DRM_MODE_PAGE_FLIP_EVENT && !queued);
  assert(front && fb - FIRST_FB != front);
  if (!strcmp(scenario, "flip")) { errno = EIO; return -1; }
  queued = fb - FIRST_FB;
  cookie = data;
  event("queued", queued);
  return 0;
}

int drmHandleEvent(int fd, drmEventContextPtr context) {
  uint32_t event_data[3];
  assert(fd == card && queued && context->version >= 2);
  assert(read(fd, event_data, sizeof event_data) == sizeof event_data);
  front = queued;
  queued = 0;
  context->page_flip_handler(fd, event_data[0], event_data[1], event_data[2], cookie);
  return 0;
}

int drmModeRmFB(int fd, uint32_t fb) {
  assert(fd == card && !front && !queued);
  unsigned bit = 1u << (fb - FIRST_FB);
  assert(registered & bit);
  registered &= ~bit;
  return 0;
}

int drmModeDestroyDumbBuffer(int fd, uint32_t handle) {
  unsigned bit = 1u << handle;
  assert(fd == card && (live & bit) && !(registered & bit));
  live &= ~bit;
  if (!live) event("released", registered);
  return 0;
}

// This seat never connects to seatd or logind. Its socket is supplied
// explicitly by the test, and the fake card must also be a socket.
#include <libseat.h>
struct libseat {
  const struct libseat_seat_listener *listener;
  void *owner;
  int fd, device, input;
  bool initial, active;
};

struct libseat *libseat_open_seat(const struct libseat_seat_listener *listener, void *owner) {
  assert(!strcmp(getenv("LIBSEAT_BACKEND"), "fixture"));
  struct libseat *seat = calloc(1, sizeof *seat);
  seat->fd = atoi(getenv("REDIWM_TEST_SEAT_FD"));
  seat->listener = listener;
  seat->owner = owner;
  seat->initial = true;
  return seat;
}

const char *libseat_seat_name(struct libseat *seat) {
  assert(seat->active);
  return "fixture-seat";
}

int libseat_get_fd(struct libseat *seat) {
  return seat->fd;
}

int libseat_dispatch(struct libseat *seat, int timeout) {
  char command = 'e';
  assert(!timeout);
  if (!seat->initial) assert(read(seat->fd, &command, 1) == 1);
  seat->initial = false;
  if (command == 'e') {
    assert(!seat->active);
    seat->active = true;
    seat->listener->enable_seat(seat, seat->owner);
  } else {
    assert(command == 'd' && seat->active);
    seat->listener->disable_seat(seat, seat->owner);
  }
  return 1;
}

int libseat_open_device(struct libseat *seat, const char *path, int *fd) {
  if (!strcmp(path, "/dev/input/fixture-only")) {
    assert(seat->active && !seat->input);
    *fd = dup(atoi(getenv("REDIWM_TEST_INPUT_FD")));
    assert(*fd > 2);
    return seat->input = *fd;
  }
  assert(seat->active && !seat->device && !strcmp(path, "/dev/dri/fixture-only"));
  assert(!handles || (!live && !registered));
  handles = 0;
  *fd = dup(atoi(getenv("REDIWM_TEST_DRM_FD")));
  assert(*fd > 2);
  return seat->device = *fd;
}

int libseat_close_device(struct libseat *seat, int id) {
  if (id == seat->input) {
    assert(seat->active && seat->input);
    seat->input = 0;
    return 0;
  }
  assert(seat->active && id == seat->device && !live && !registered && !front);
  seat->device = 0;
  card = -1;
  return 0;
}

int libseat_disable_seat(struct libseat *seat) {
  assert(!seat->device && !seat->input && seat->active);
  seat->active = false;
  assert(write(seat->fd, "paused", 6) == 6);
  return 0;
}

int libseat_close_seat(struct libseat *seat) {
  assert(!seat->device && !seat->input);
  free(seat);
  return 0;
}
