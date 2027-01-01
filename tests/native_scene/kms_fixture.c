// Noninstalled single-connector DRM fixture. Only the socketpair passed
// by kms.py is a simulated card. Scanout storage is a private file.
#define _GNU_SOURCE
#include <assert.h>
#include <gbm.h>
#include <linux/dma-buf.h>
#include <sys/ioctl.h>
#include <poll.h>
#include <fcntl.h>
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
static int card = -1, storage, managed_card = -1;
static unsigned handles, live, registered, front[2], queued[2];
static void *cookie[2];
static bool dual, watch_seat, configured;
// The login manager takes the card away before it says so, as systemd does.
static bool revoked, taken;
bool fixture_revoked(void) { return revoked; }
static int connected = 2;
enum { SECOND_WIDTH = 256, SECOND_HEIGHT = 192 };

// "settings-app" runs the real Settings window, which needs room, several
// modes to choose from and one the driver refuses. Its scanout slots are larger.
static bool settings_app, ipc_suite;
enum { APP_PITCH = 1280 * 4 + 64, APP_SEGMENT = 8 << 20 };
static const struct { int width, height, clock, htotal, vtotal; } app_modes[2][4] = {
  // Refresh rate = clock * 1000 / (htotal * vtotal): 60, 75, 60 and 60 Hz.
  {{1280, 800, 72000, 1500, 800}, {1280, 800, 90000, 1500, 800}, {1024, 768, 57600, 1200, 800}, {800, 600, 36000, 1000, 600}},
  {{1024, 768, 57600, 1200, 800}, {640, 480, 28800, 800, 600}},
};
static uint32_t app_width[5], app_height[5]; // by buffer handle

// The "refused" scenarios begin with another session's picture on both displays.
// Their driver refuses what a file lists as "display:width:clock" at that moment.
static bool inherited[2];

static bool refuses(unsigned connector, const drmModeModeInfo *mode) {
  const char *path = getenv("REDIWM_TEST_REFUSED");
  if (!path) return mode->hdisplay == 800;
  FILE *file = fopen(path, "r");
  assert(file);
  unsigned display, width, clock;
  bool found = false;
  while (fscanf(file, "%u:%u:%u", &display, &width, &clock) == 3)
    found |= display == connector - CONNECTOR && width == mode->hdisplay && clock == mode->clock;
  fclose(file);
  return found;
}

static size_t pitch_of(void) { return settings_app ? APP_PITCH : PITCH; }
static size_t segment(void) { return settings_app ? APP_SEGMENT : SEGMENT; }

static bool dimensions(unsigned index, uint32_t w, uint32_t h) {
  if (settings_app) return w >= 640 && w <= 1280 && h >= 480 && h <= 800;
  return index == 0 ? w == WIDTH && h == HEIGHT :
                      dual && index == 1 && w == SECOND_WIDTH && h == SECOND_HEIGHT;
}

static unsigned head(uint32_t crtc) {
  assert(crtc == CRTC || (dual && crtc == CRTC + 1));
  if (settings_app) return crtc - CRTC;
  return dual ? CRTC + 1 - crtc : 0;
}
static const char *scenario;

static void event(const char *action, unsigned value) {
  char text[100];
  int count = snprintf(text, sizeof text, "%s %u", action, value);
  assert(send(card, text, count, MSG_NOSIGNAL) == count);
}

static int denied(const char *action) {
  event(action, 0);
  errno = EACCES;
  return -1;
}

int drmIsMaster(int fd) {
  if (fd == managed_card) return !revoked && strcmp(getenv("REDIWM_TEST_KMS_CASE"), "seat-unowned") != 0;
  int (*query)(int) = dlsym(RTLD_NEXT, "drmIsMaster");
  return query(fd);
}

drmModeResPtr drmModeGetResources(int fd) {
  assert(strcmp(getenv("REDIWM_TEST_KMS_CASE"), "seat-unowned"));
  struct stat info;
  assert(fstat(fd, &info) == 0 && S_ISSOCK(info.st_mode));
  card = fd;
  storage = atoi(getenv("REDIWM_TEST_SCANOUT_FD"));
  scenario = getenv("REDIWM_TEST_KMS_CASE");
  drmModeResPtr result = calloc(1, sizeof *result);
  bool hotplug = !strcmp(scenario, "hotplug") || !strcmp(scenario, "stacked");
  configured = !strcmp(scenario, "settings");
  bool refused = !strncmp(scenario, "refused", 7);
  static bool begun;
  if (refused && !begun) inherited[0] = inherited[1] = true;
  begun = true;
  ipc_suite = !strcmp(scenario, "ipc-suite");
  settings_app = refused || !strncmp(scenario, "settings-", 9) || ipc_suite;
  static int suite_outputs;
  if (ipc_suite && !suite_outputs) {
    const char *requested = getenv("REDIWM_TEST_IPC_OUTPUTS");
    assert(requested && (!strcmp(requested, "1") || !strcmp(requested, "2")));
    connected = suite_outputs = atoi(requested); // The monitor changes it later.
  }
  bool pair = configured || (settings_app && (!ipc_suite || suite_outputs == 2)) || !strcmp(scenario, "sleep") || !strcmp(scenario, "login") || !strcmp(scenario, "poweroff") || !strcmp(scenario, "unproven") || !strcmp(scenario, "keylight") || !strcmp(scenario, "dual") || !strcmp(scenario, "lock") || hotplug;
  if (!live) dual = pair && connected == 2;
  result->count_crtcs = result->count_connectors = pair ? 2 : 1;
  result->crtcs = malloc(2 * sizeof(uint32_t));
  if (configured) result->count_connectors = 3;
  result->connectors = malloc(3 * sizeof(uint32_t));
  *result->crtcs = CRTC;
  *result->connectors = CONNECTOR;
  result->connectors[1] = CONNECTOR + 1;
  result->connectors[2] = CONNECTOR + 2;
  result->crtcs[1] = CRTC + 1;
  return result;
}

// Reports the last entry of each channel, which is what white becomes.
// "carried": with a frame, so nothing waited for the hardware.
enum { GAMMA = 256 };
extern uint64_t fixture_table[2] __attribute__((weak));
void fixture_gamma(uint32_t crtc, bool carried, const uint16_t *r, const uint16_t *g, const uint16_t *b, uint32_t size);
void fixture_gamma(uint32_t crtc, bool carried, const uint16_t *r, const uint16_t *g, const uint16_t *b, uint32_t size) {
  assert(!r[0] && !g[0] && !b[0]);
  for (unsigned i = 1; i < size; i++) assert(r[i] >= r[i - 1] && g[i] >= g[i - 1] && b[i] >= b[i - 1]);
  event(carried ? "carried" : "waited", crtc - CRTC);
  event("gamma", crtc - CRTC);
  event("red", r[size - 1]); event("green", g[size - 1]); event("blue", b[size - 1]);
  event("middle", r[size / 2]);
}

void fixture_vrr(uint32_t crtc, bool on);
void fixture_vrr(uint32_t crtc, bool on) { event(on ? "variable" : "fixed", crtc - CRTC); }

int drmModeCrtcSetGamma(int fd, uint32_t crtc, uint32_t size, const uint16_t *r, const uint16_t *g, const uint16_t *b) {
  assert(fd == card && settings_app && size == GAMMA);
  // The kernel keeps it as a table too, also a neutral one.
  if (fixture_table) fixture_table[crtc - CRTC] = 1;
  fixture_gamma(crtc, false, r, g, b, size);
  return 0;
}

drmModeCrtcPtr drmModeGetCrtc(int fd, uint32_t id) {
  assert(fd == card && (id == CRTC || id == CRTC + 1));
  drmModeCrtcPtr crtc = calloc(1, sizeof *crtc);
  crtc->crtc_id = id;
  crtc->gamma_size = settings_app ? GAMMA : 0;
  crtc->mode_valid = !strcmp(scenario, "active") || !strcmp(scenario, "seat-active");
  if (inherited[id - CRTC]) crtc->mode_valid = 1;
  if (!strcmp(scenario, "seat-active") || inherited[id - CRTC]) crtc->buffer_id = 99; /* Previous owner's buffer, never reused. */
  return crtc;
}

drmModeConnectorPtr drmModeGetConnector(int fd, uint32_t id) {
  assert(fd == card && (id == CONNECTOR || id == CONNECTOR + 1 || (configured && id == CONNECTOR + 2)));
  drmModeConnectorPtr connector = calloc(1, sizeof *connector);
  connector->connector_id = id;
  connector->connection = configured || id - CONNECTOR < (unsigned)connected ? DRM_MODE_CONNECTED : DRM_MODE_DISCONNECTED;
  if (ipc_suite) {
    connector->mmWidth = 300;
    connector->mmHeight = 169;
    connector->count_modes = 1;
    connector->modes = calloc(1, sizeof(drmModeModeInfo));
    connector->modes[0] = (drmModeModeInfo){.hdisplay = 1280, .vdisplay = 720,
      .clock = 74250, .htotal = 1650, .vtotal = 750, .type = DRM_MODE_TYPE_PREFERRED};
    return connector;
  }
  if (settings_app) {
    unsigned index = id - CONNECTOR;
    connector->mmWidth = 338;
    connector->mmHeight = 211;
    if (inherited[1 - index]) connector->encoder_id = index + 1;
    connector->count_modes = index ? 2 : 4;
    connector->modes = calloc(connector->count_modes, sizeof(drmModeModeInfo));
    for (int i = 0; i < connector->count_modes; i++)
      connector->modes[i] = (drmModeModeInfo){.hdisplay = app_modes[index][i].width, .vdisplay = app_modes[index][i].height,
                                              .clock = app_modes[index][i].clock, .htotal = app_modes[index][i].htotal,
                                              .vtotal = app_modes[index][i].vtotal, .type = i ? 0 : DRM_MODE_TYPE_PREFERRED};
    return connector;
  }
  connector->count_modes = 2;
  connector->modes = calloc(2, sizeof(drmModeModeInfo));
  connector->modes[0] = (drmModeModeInfo){.hdisplay = 640, .vdisplay = 480, .clock = 25175,
                                          .htotal = 800, .vtotal = 525};
  connector->modes[1] = (drmModeModeInfo){.hdisplay = WIDTH, .vdisplay = HEIGHT, .clock = 6000,
                                          .htotal = 400, .vtotal = 250, .type = DRM_MODE_TYPE_PREFERRED};
  if (configured && id == CONNECTOR + 2) {
    // The configured primary advertises both 90 Hz and a preferred 60 Hz.
    connector->modes[0] = connector->modes[1];
    connector->modes[0].clock = 9000;
    connector->modes[0].type = 0;
  } else if (configured || id != CONNECTOR) {
    connector->modes[1].hdisplay = SECOND_WIDTH;
    connector->modes[1].vdisplay = SECOND_HEIGHT;
    connector->modes[1].clock = 7500;
  }
  return connector;
}

// Only the first controller can drive the second display (see below).
drmModeEncoderPtr drmModeGetEncoder(int fd, uint32_t id) {
  assert(fd == card && (id == 1 || id == 2));
  drmModeEncoderPtr encoder = calloc(1, sizeof *encoder);
  encoder->crtc_id = CRTC + 2 - id;
  return encoder;
}

uint32_t drmModeConnectorGetPossibleCrtcs(int fd, const drmModeConnector *connector) {
  assert(fd == card);
  // Only the first connector is flexible. A greedy assignment of CRTC
  // zero to it would strand the second connector.
  if (configured) return connector->connector_id == CONNECTOR + 2 ? 2 : 1;
  return connected == 2 && connector->connector_id == CONNECTOR ? 3 : 1;
}

int drmGetCap(int fd, uint64_t capability, uint64_t *value) {
  if (fd != card) {
    int (*query)(int, uint64_t, uint64_t *) = dlsym(RTLD_NEXT, "drmGetCap");
    return query(fd, capability, value);
  }
  if (!strcmp(scenario, "plane") && (capability == DRM_CAP_CURSOR_WIDTH || capability == DRM_CAP_CURSOR_HEIGHT)) {
    *value = 64;
    return 0;
  }
  if (settings_app && capability == DRM_CAP_ASYNC_PAGE_FLIP) {
    *value = 1;
    return 0;
  }
  if (capability != DRM_CAP_TIMESTAMP_MONOTONIC &&
      (capability != DRM_CAP_ADDFB2_MODIFIERS || !getenv("REDIWM_TEST_GPU_NODE"))) return -EINVAL;
  *value = 1;
  return 0;
}

int drmModeCreateDumbBuffer(int fd, uint32_t w, uint32_t h, uint32_t bpp, uint32_t flags,
                            uint32_t *handle, uint32_t *pitch, uint64_t *size) {
  assert(fd == card && dimensions(handles / 2, w, h) && bpp == 32 && !flags);
  if (settings_app && !live) handles = 0;
  *handle = ++handles;
  assert(handles <= (dual ? 4u : 2u));
  live |= 1u << handles;
  *pitch = pitch_of();
  *size = settings_app ? pitch_of() * h : BUFFER_SIZE;
  app_width[*handle] = w;
  app_height[*handle] = h;
  return 0;
}

int drmModeMapDumbBuffer(int fd, uint32_t handle, uint64_t *offset) {
  assert(fd == card && (live & (1u << handle)));
  *offset = (handle - 1) * segment();
  return 0;
}

void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
  static void *(*map)(void *, size_t, int, int, int, off_t);
  if (!map) map = dlsym(RTLD_NEXT, "mmap");
  if (card >= 0 && fd == card) {
    assert(offset >= 0 && (size_t)offset < 4 * segment() && offset % segment() == 0);
    assert(length == (settings_app ? pitch_of() * app_height[offset / segment() + 1] : BUFFER_SIZE));
    fd = storage;
  }
  return map(addr, length, prot, flags, fd, offset);
}

int drmModeAddFB2(int fd, uint32_t w, uint32_t h, uint32_t format, const uint32_t ids[4],
                  const uint32_t pitches[4], const uint32_t offsets[4], uint32_t *id, uint32_t flags) {
  assert(fd == card && dimensions((ids[0] - 1) / 2, w, h) && !offsets[0] && !flags);
  assert(format == DRM_FORMAT_XRGB8888 && pitches[0] == pitch_of() && (!settings_app || (app_width[ids[0]] == w && app_height[ids[0]] == h)));
  if (!strcmp(scenario, "allocation") && ids[0] == 2) return -ENOMEM;
  registered |= 1u << ids[0];
  *id = FIRST_FB + ids[0];
  return 0;
}

// Render nodes can allocate real scanout images without KMS privileges.
// Only this test reads the pixels back into the simulated display.
enum { FIRST_GPU_FB = 200, FIRST_CLIENT_FB = 300 };
static uint32_t scanned, flipping, next_client;
static struct gbm_bo *targets[2], *cursor_bo;
static bool cursor_set;
static unsigned allocated;
static int render_fd = -1;

struct gbm_device *gbm_create_device(int fd) {
  struct gbm_device *(*create)(int) = dlsym(RTLD_NEXT, "gbm_create_device");
  if (fd != card) return create(fd);
  assert(getenv("REDIWM_TEST_GPU_NODE"));
  render_fd = open(getenv("REDIWM_TEST_GPU_NODE"), O_RDWR | O_CLOEXEC);
  assert(render_fd >= 0);
  return create(render_fd);
}

struct gbm_bo *gbm_bo_create(struct gbm_device *device, uint32_t width, uint32_t height,
                             uint32_t format, uint32_t flags) {
  struct gbm_bo *(*create)(struct gbm_device *, uint32_t, uint32_t, uint32_t, uint32_t) =
      dlsym(RTLD_NEXT, "gbm_bo_create");
  if (render_fd < 0 || gbm_device_get_fd(device) != render_fd) return create(device, width, height, format, flags);
  uint64_t linear = DRM_FORMAT_MOD_LINEAR;
  if ((flags & GBM_BO_USE_CURSOR) && !strcmp(scenario, "plane")) {
    assert(width == 64 && height == 64 && format == DRM_FORMAT_ARGB8888);
    return cursor_bo = gbm_bo_create_with_modifiers2(device, width, height, format, &linear, 1,
                                                     GBM_BO_USE_RENDERING);
  }
  assert(allocated < 2);
  return targets[allocated++] = gbm_bo_create_with_modifiers2(device, width, height, format, &linear, 1,
                                                             GBM_BO_USE_RENDERING);
}

int gbm_bo_write(struct gbm_bo *bo, const void *data, size_t count) {
  if (bo != cursor_bo) {
    int (*write_bo)(struct gbm_bo *, const void *, size_t) = dlsym(RTLD_NEXT, "gbm_bo_write");
    return write_bo(bo, data, count);
  }
  assert(count == 64 * 64 * 4);
  const uint32_t *pixels = data;
  assert(pixels[0] == 0xffdd7755 && pixels[1] == 0 && pixels[64] == 0);
  return 0;
}

int drmModeSetCursor(int fd, uint32_t crtc, uint32_t handle, uint32_t width, uint32_t height) {
  assert(fd == card && crtc == CRTC);
  if (revoked) { cursor_set = false; errno = EACCES; return -1; }
  if (handle) assert(handle == gbm_bo_get_handle(cursor_bo).u32 && width == 64 && height == 64);
  cursor_set = handle != 0;
  return 0;
}

int drmModeMoveCursor(int fd, uint32_t crtc, int x, int y) {
  if (revoked) { errno = EACCES; return -1; }
  assert(fd == card && crtc == CRTC && cursor_set);
  event("cursor", y * WIDTH + x);
  return 0;
}

int drmModeAddFB2WithModifiers(int fd, uint32_t w, uint32_t h, uint32_t format, const uint32_t ids[4],
    const uint32_t pitches[4], const uint32_t offsets[4], const uint64_t modifiers[4], uint32_t *id, uint32_t flags) {
  assert(fd == card && w == WIDTH && h == HEIGHT && flags == DRM_MODE_FB_MODIFIERS);
  bool hdr = !strncmp(scenario, "hdr", 3);
  if (!strcmp(scenario, "bypass") && allocated == 2 && ids[0] != gbm_bo_get_handle(targets[1]).u32) {
    assert(format == DRM_FORMAT_XRGB8888 || format == DRM_FORMAT_XBGR8888);
    *id = FIRST_CLIENT_FB + ++next_client;
    return 0;
  }
  assert(format == (hdr ? DRM_FORMAT_XRGB2101010 : DRM_FORMAT_XRGB8888));
  assert(!offsets[0] && pitches[0] >= w * 4 && !modifiers[0]);
  assert(allocated && ids[0] == gbm_bo_get_handle(targets[allocated - 1]).u32);
  *id = FIRST_GPU_FB + allocated;
  return 0;
}

static unsigned inspect(unsigned fb) {
  if (render_fd < 0 || !fb || !strcmp(scenario, "hdr-refused") ||
      (!strcmp(scenario, "hdr-rollback") && fb < FIRST_GPU_FB)) return fb;
  assert(fb > FIRST_GPU_FB && fb <= FIRST_GPU_FB + 2);
  unsigned slot = fb - FIRST_GPU_FB - 1;
  uint32_t stride = gbm_bo_get_stride(targets[slot]);
  int fd = gbm_bo_get_fd(targets[slot]);
  struct pollfd wait = {.fd = fd, .events = POLLIN};
  assert(fd >= 0 && poll(&wait, 1, 3000) == 1);
  struct dma_buf_sync access = {.flags = DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ};
  assert(ioctl(fd, DMA_BUF_IOCTL_SYNC, &access) == 0);
  uint8_t *bytes = mmap(NULL, stride * HEIGHT, PROT_READ, MAP_SHARED, fd, 0);
  assert(bytes != MAP_FAILED);
  // XRGB leaves the high byte undefined. Model an opaque scanout.
  for (int y = 0; y < HEIGHT; y++) {
    uint32_t row[WIDTH];
    uint32_t opaque = !strcmp(scenario, "hdr") ? 0xc0000000 : 0xff000000;
    for (int x = 0; x < WIDTH; x++) row[x] = ((uint32_t *)(bytes + y * stride))[x] | opaque;
    assert(pwrite(storage, row, sizeof row, slot * SEGMENT + y * PITCH) == sizeof row);
  }
  munmap(bytes, stride * HEIGHT);
  access.flags = DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ;
  assert(ioctl(fd, DMA_BUF_IOCTL_SYNC, &access) == 0);
  close(fd);
  return FIRST_FB + slot + 1;
}

int drmModeSetCrtc(int fd, uint32_t crtc, uint32_t fb, uint32_t x, uint32_t y,
                   uint32_t *connectors, int count, drmModeModeInfoPtr mode) {
  unsigned index = head(crtc);
  if (revoked) { errno = EACCES; return -1; }
  if (!fb) scanned = flipping = 0;
  assert(fd == card && !x && !y && strcmp(scenario, "active"));
  if (settings_app && fb) {
    // A trial of the mode comes before the first real frame.
    unsigned handle = fb - FIRST_FB;
    assert(count == 1 && *connectors >= CONNECTOR && *connectors <= CONNECTOR + 1 && !queued[index]);
    assert(app_width[handle] == mode->hdisplay && app_height[handle] == mode->vdisplay);
    if (refuses(*connectors, mode)) {
      event("refused", index);
      if (!strcmp(scenario, "refused-login") && *connectors == CONNECTOR)
        event("refused-login-rejected-clock", mode->clock);
      errno = EINVAL;
      return -1;
    }
    front[index] = handle;
    inherited[index] = false;
    event("enabled", index * 10 + handle);
    // The first connector can be assigned CRTC 1, not CRTC 0.
    // Qualify the requested connector, regardless of controller assignment.
    if (!strcmp(scenario, "refused-login") && *connectors == CONNECTOR)
      event("refused-login-clock", mode->clock);
  } else if (fb) {
    fb = inspect(fb);
    unsigned expected = configured ? (index ? CONNECTOR : CONNECTOR + 2) : CONNECTOR + index;
    assert(count == 1 && *connectors == expected && dimensions(index, mode->hdisplay, mode->vdisplay) && !front[index]);
    if (configured && !index) assert(mode->clock == 9000);
    if (!strcmp(scenario, "modeset")) { errno = EINVAL; return -1; }
    front[index] = fb - FIRST_FB;
    event("enabled", front[index]);
  } else {
    assert((front[index] || inherited[index]) && !count && !mode);
    inherited[index] = false;
    queued[index] = front[index] = 0;
    event("disabled", index);
  }
  return 0;
}

// An errno while the controller is at work.
int fixture_busy(uint32_t crtc) __attribute__((weak));
int fixture_async(uint32_t crtc) __attribute__((weak));
int fixture_flip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data);

int drmModePageFlip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data) {
  int error = settings_app && fixture_busy ? fixture_busy(crtc) : 0;
  if (error) { event("flip-busy", head(crtc)); errno = error; return -error; }
  return fixture_flip(fd, crtc, fb, flags, data);
}

int fixture_flip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data) {
  unsigned index = head(crtc);
  if (revoked) return denied("denied");
  bool immediate = settings_app && flags & DRM_MODE_PAGE_FLIP_ASYNC;
  if (immediate) {
    int error = fixture_async ? fixture_async(crtc) : 0;
    if (error) { event("refused-async", index); errno = error; return -error; }
  }
  assert(fd == card && (immediate || flags == DRM_MODE_PAGE_FLIP_EVENT) && !queued[index]);
  if (!strcmp(scenario, "bypass")) {
    flipping = fb;
    fb = FIRST_FB + (3 - front[index]);
  } else fb = inspect(fb);
  assert(front[index] && fb - FIRST_FB != front[index]);
  if (!strcmp(scenario, "flip")) { errno = EIO; return -1; }
  queued[index] = fb - FIRST_FB;
  cookie[index] = data;
  event(immediate ? "async" : "queued", (settings_app ? index * 10 : 0) + queued[index]);
  return 0;
}

int drmHandleEvent(int fd, drmEventContextPtr context) {
  uint32_t event_data[4];
  assert(fd == card && context->version >= 2);
  assert(read(fd, event_data, sizeof event_data) == sizeof event_data);
  unsigned index = event_data[3];
  // The display was switched off meanwhile. Closing a real card drops these.
  if (settings_app && !queued[index]) return 0;
  assert(index < 2 && queued[index]);
  if (!strcmp(scenario, "bypass")) {
    scanned = flipping;
    flipping = 0;
  }
  front[index] = queued[index];
  queued[index] = 0;
  context->page_flip_handler(fd, event_data[0], event_data[1], event_data[2], cookie[index]);
  return 0;
}

// The next session takes the controllers, or closing the card frees them.
static void leave_scanout(void) {
  scanned = flipping = 0;
  for (unsigned i = 0; i < 2; i++) {
    if (front[i]) event("disabled", i);
    front[i] = queued[i] = 0;
  }
}

int drmModeRmFB(int fd, uint32_t fb) {
  if (revoked) leave_scanout();
  if (fb > FIRST_CLIENT_FB) {
    assert(fd == card && fb != scanned && fb != flipping);
    return 0;
  }
  assert(fd == card && !front[0] && !front[1] && !queued[0] && !queued[1]);
  if (fb > FIRST_GPU_FB) return 0;
  unsigned bit = 1u << (fb - FIRST_FB);
  assert(registered & bit);
  registered &= ~bit;
  return 0;
}

int drmModeDestroyDumbBuffer(int fd, uint32_t handle) {
  unsigned bit = 1u << handle;
  assert(fd == card && (live & bit) && !(registered & bit));
  live &= ~bit;
  if (!live) {
    assert(!cursor_set);
    if (getenv("REDIWM_TEST_GPU_NODE")) assert(render_fd >= 0 && allocated == 2);
    if (render_fd >= 0) close(render_fd);
    event("released", registered);
  }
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
  watch_seat = true;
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
  // Another VT is in front, until the test brings this one there.
  if (seat->initial && !strcmp(getenv("REDIWM_TEST_KMS_CASE"), "startup")) {
    seat->initial = false;
    return 0;
  }
  if (!seat->initial) assert(read(seat->fd, &command, 1) == 1);
  seat->initial = false;
  if (command == 'e') {
    assert(!seat->active);
    seat->active = true;
    seat->listener->enable_seat(seat, seat->owner);
  } else if (command == 'x') { // back, and away again before the card is open
    assert(!seat->active);
    seat->active = taken = true;
    seat->listener->enable_seat(seat, seat->owner);
  } else if (command == 'r' || command == 'R') {
    revoked = true; // and nobody knows yet
    taken = command == 'R'; // nor will it come back
  } else {
    assert(command == 'd' && seat->active);
    taken = false;
    revoked = true;
    leave_scanout();
    // The other session has the card already, and sets a table of its own.
    if (fixture_table && !strcmp(scenario, "settings-app")) for (unsigned i = 0; i < 2; i++) {
      fixture_table[i] = 1;
      event("gamma", i);
      event("red", 65535); event("green", 65535); event("blue", 65535);
    }
    seat->listener->disable_seat(seat, seat->owner);
    // The other session uses both displays.
    if (!strncmp(scenario, "refused", 7)) inherited[0] = inherited[1] = true;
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
  assert(seat->active && !seat->device);
  const char *selector = getenv("REDIWM_NATIVE_CARD");
  assert(!strcmp(path, selector ? "/dev/dri/by-path/fixture-only-card" : "/dev/dri/fixture-only"));
  assert(!handles || (!live && !registered));
  handles = 0;
  *fd = dup(atoi(getenv("REDIWM_TEST_DRM_FD")));
  assert(*fd > 2);
  managed_card = *fd;
  revoked = taken;
  return seat->device = *fd;
}

int libseat_close_device(struct libseat *seat, int id) {
  if (id == seat->input) {
    assert(seat->active && seat->input);
    seat->input = 0;
    return 0;
  }
  assert(seat->active && id == seat->device && !live && !registered && !front[0] && !front[1]);
  seat->device = 0;
  card = managed_card = -1;
  return 0;
}

int libseat_switch_session(struct libseat *seat, int session) {
  assert(seat->active);
  char text[8];
  int count = snprintf(text, sizeof text, "vt %d", session);
  assert(write(seat->fd, text, count) == count);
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

// Only the private seat's DRM monitor is synthetic. Other udev users
// (including the EGL implementation) keep their own real contexts.
#include <libudev.h>
static int monitor_fd = -1;
static char monitor_cookie, change_cookie, pointer_cookie, app_cookies[4];
#define MONITOR ((struct udev_monitor *)&monitor_cookie)
#define CHANGE ((struct udev_device *)&change_cookie)
#define POINTER ((struct udev_device *)&pointer_cookie)
struct udev_device *fixture_pointer_udev(void) { return POINTER; }
struct udev_device *fixture_app_udev(unsigned kind) { return (struct udev_device *)&app_cookies[kind]; }
static int app_device(struct udev_device *device) {
  for (int i = 0; i < 4; i++) if (device == fixture_app_udev(i)) return i;
  return -1;
}
#define NEXT(name) ((__typeof__(&name))dlsym(RTLD_NEXT, #name))

struct udev_monitor *udev_monitor_new_from_netlink(struct udev *udev, const char *name) {
  const char *value = getenv("REDIWM_TEST_MONITOR_FD");
  if (!watch_seat || !value || monitor_fd >= 0 || strcmp(name, "udev"))
    return NEXT(udev_monitor_new_from_netlink)(udev, name);
  monitor_fd = atoi(value);
  return MONITOR;
}

int udev_monitor_filter_add_match_subsystem_devtype(struct udev_monitor *monitor,
                                                    const char *subsystem, const char *type) {
  if (monitor != MONITOR) return NEXT(udev_monitor_filter_add_match_subsystem_devtype)(monitor, subsystem, type);
  assert(!strcmp(subsystem, "drm"));
  return 0;
}

int udev_monitor_enable_receiving(struct udev_monitor *monitor) {
  return monitor == MONITOR ? 0 : NEXT(udev_monitor_enable_receiving)(monitor);
}

int udev_monitor_get_fd(struct udev_monitor *monitor) {
  return monitor == MONITOR ? monitor_fd : NEXT(udev_monitor_get_fd)(monitor);
}

struct udev_device *udev_monitor_receive_device(struct udev_monitor *monitor) {
  if (monitor != MONITOR) return NEXT(udev_monitor_receive_device)(monitor);
  char value;
  assert(read(monitor_fd, &value, 1) == 1);
  assert(value >= '0' && value <= '2');
  connected = value - '0';
  return CHANGE;
}

const char *udev_device_get_devnode(struct udev_device *device) {
  return device == CHANGE ? "/dev/dri/fixture-only" : NEXT(udev_device_get_devnode)(device);
}

const char *udev_device_get_syspath(struct udev_device *device) {
  return app_device(device) >= 0 ? "/sys/devices/fixture/input" : NEXT(udev_device_get_syspath)(device);
}

const char *udev_device_get_property_value(struct udev_device *device, const char *key) {
  int kind = app_device(device);
  if (kind >= 0) {
    static const char *const tags[] = {"ID_INPUT_KEYBOARD", "ID_INPUT_MOUSE", "ID_INPUT_TOUCHPAD", "ID_INPUT_TOUCHSCREEN"};
    static const char *const serials[] = {"app-keyboard", "app-mouse", "app-touchpad", "app-touchscreen"};
    if (!strcmp(key, tags[kind])) return "1";
    if (!strcmp(key, "ID_SERIAL_SHORT")) return serials[kind];
    return strcmp(key, "ID_USB_INTERFACE_NUM") ? NULL : "00";
  }
  if (device == POINTER) {
    bool touchscreen = scenario && (!strcmp(scenario, "hotplug") || !strcmp(scenario, "stacked"));
    if (!strcmp(key, "ID_INPUT_TOUCHPAD")) return touchscreen ? NULL : "1";
    if (!strcmp(key, "ID_INPUT_TOUCHSCREEN")) return touchscreen ? "1" : NULL;
    if (!strcmp(key, "ID_SERIAL_SHORT")) return touchscreen ? "fixture-touchscreen-1" : "fixture-touchpad-1";
    if (!strcmp(key, "ID_USB_INTERFACE_NUM")) return "00";
    return NULL;
  }
  if (device != CHANGE) return NEXT(udev_device_get_property_value)(device, key);
  assert(!strcmp(key, "HOTPLUG"));
  return "1";
}

const char *udev_device_get_sysattr_value(struct udev_device *device, const char *key) {
  if (device == POINTER || app_device(device) >= 0) return !strcmp(key, "id/bustype") ? "0003" : NULL;
  return NEXT(udev_device_get_sysattr_value)(device, key);
}

struct udev_device *udev_device_get_parent(struct udev_device *device) {
  return device == POINTER || app_device(device) >= 0 ? NULL : NEXT(udev_device_get_parent)(device);
}

struct udev_device *udev_device_unref(struct udev_device *device) {
  return device == CHANGE || device == POINTER || app_device(device) >= 0 ? NULL : NEXT(udev_device_unref)(device);
}

struct udev_monitor *udev_monitor_unref(struct udev_monitor *monitor) {
  if (monitor != MONITOR) return NEXT(udev_monitor_unref)(monitor);
  monitor_fd = -1;
  return NULL;
}
