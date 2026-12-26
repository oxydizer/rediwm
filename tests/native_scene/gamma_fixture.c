// The atomic API as far as a color table needs it: a commit with a frame and
// the table of its controller. Everything else is in kms_fixture.c. Not linked
// with hdr_fixture.c, which has these functions for one HDR display.
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

void fixture_gamma(uint32_t crtc, bool carried, const uint16_t *r, const uint16_t *g, const uint16_t *b, uint32_t size);
int fixture_flip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data, bool waited);
uint64_t fixture_table[2]; // GAMMA_LUT of each controller

enum { CRTC = 41, PLANE = 71, TYPE = 1, FB, LUT, LUT_SIZE, BLOBS = 500, SIZE = 1024 };
static const char *names[] = {NULL, "type", "FB_ID", "GAMMA_LUT", "GAMMA_LUT_SIZE"};
static struct drm_color_lut *blobs[8];
static bool at_work;
static bool settings_app(void) { return !strcmp(getenv("REDIWM_TEST_KMS_CASE"), "settings-app"); }

int drmSetClientCap(int fd, uint64_t cap, uint64_t value) {
  (void)fd;
  assert(value <= 1);
  // The other scenarios have a driver without atomic commits.
  if (cap == DRM_CLIENT_CAP_ATOMIC && settings_app()) return 0;
  return -EOPNOTSUPP;
}

drmModePlaneRes *drmModeGetPlaneResources(int fd) {
  (void)fd;
  drmModePlaneRes *planes = calloc(1, sizeof *planes);
  planes->count_planes = 2;
  planes->planes = malloc(2 * sizeof *planes->planes);
  planes->planes[0] = PLANE;
  planes->planes[1] = PLANE + 1;
  return planes;
}

drmModePlane *drmModeGetPlane(int fd, uint32_t id) {
  (void)fd;
  assert(id == PLANE || id == PLANE + 1);
  drmModePlane *plane = calloc(1, sizeof *plane);
  plane->plane_id = id;
  plane->crtc_id = CRTC + id - PLANE;
  return plane;
}

drmModeObjectProperties *drmModeObjectGetProperties(int fd, uint32_t id, uint32_t type) {
  (void)fd;
  bool plane = type == DRM_MODE_OBJECT_PLANE;
  if (!plane && type != DRM_MODE_OBJECT_CRTC) return NULL;
  drmModeObjectProperties *props = calloc(1, sizeof *props);
  props->count_props = 2;
  props->props = calloc(2, sizeof *props->props);
  props->prop_values = calloc(2, sizeof *props->prop_values);
  props->props[0] = plane ? TYPE : LUT;
  props->prop_values[0] = plane ? DRM_PLANE_TYPE_PRIMARY : fixture_table[id - CRTC];
  props->props[1] = plane ? FB : LUT_SIZE;
  props->prop_values[1] = plane ? 0 : SIZE;
  return props;
}

drmModePropertyRes *drmModeGetProperty(int fd, uint32_t key) {
  (void)fd;
  drmModePropertyRes *prop = calloc(1, sizeof *prop);
  prop->prop_id = key;
  strcpy(prop->name, names[key]);
  return prop;
}

int drmModeCreatePropertyBlob(int fd, const void *data, size_t size, uint32_t *id) {
  (void)fd;
  assert(size == SIZE * sizeof(struct drm_color_lut));
  for (unsigned i = 0; i < sizeof blobs / sizeof *blobs; i++) if (!blobs[i]) {
    blobs[i] = malloc(size);
    memcpy(blobs[i], data, size);
    *id = BLOBS + i;
    return 0;
  }
  assert(!"color tables are not given back");
  return -ENOMEM;
}

int drmModeDestroyPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  assert(blobs[id - BLOBS]);
  free(blobs[id - BLOBS]);
  blobs[id - BLOBS] = NULL;
  return 0;
}

struct _drmModeAtomicReq { uint32_t crtc, fb; uint64_t lut; bool colors; };
static int refusal(const char *name);
drmModeAtomicReq *drmModeAtomicAlloc(void) {
  return refusal("REDIWM_TEST_REFUSE_REQUEST") ? NULL : calloc(1, sizeof(drmModeAtomicReq));
}
void drmModeAtomicFree(drmModeAtomicReq *request) { free(request); }

int drmModeAtomicAddProperty(drmModeAtomicReq *request, uint32_t id, uint32_t key, uint64_t value) {
  if (key == FB) {
    request->crtc = CRTC + id - PLANE;
    request->fb = value;
  } else {
    assert(key == LUT && (!request->crtc || request->crtc == id));
    request->crtc = id;
    request->colors = true;
    request->lut = value;
  }
  return 1;
}

// The test asks for refusals with a file: an errno, and how many times.
static int refusal(const char *name) {
  const char *path = getenv(name);
  FILE *file = path ? fopen(path, "r+") : NULL;
  if (!file) return 0;
  int error = 0, times = 0;
  assert(fscanf(file, "%d %d", &error, &times) == 2);
  if (times > 0) {
    rewind(file);
    fprintf(file, "%d %d \n", error, times - 1);
  } else error = 0;
  fclose(file);
  return error;
}

int drmModeAtomicCommit(int fd, drmModeAtomicReq *request, uint32_t flags, void *data) {
  if (!request->colors) {
    // Waits for a controller at work, which this one no longer is.
    assert(request->fb && flags == DRM_MODE_PAGE_FLIP_EVENT);
    return fixture_flip(fd, request->crtc, request->fb, DRM_MODE_PAGE_FLIP_EVENT, data, true);
  }
  bool carried = request->fb;
  assert(flags == (carried ? DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT : 0) && carried == !!data);
  int error = carried ? refusal("REDIWM_TEST_REFUSE_COLOR") : 0;
  at_work = error == EBUSY;
  if (error) return -error;
  uint16_t r[SIZE], g[SIZE], b[SIZE];
  const struct drm_color_lut *table = request->lut ? blobs[request->lut - BLOBS] : NULL;
  assert(table || !request->lut);
  for (unsigned i = 0; i < SIZE; i++) {
    uint16_t linear = i * 65535 / (SIZE - 1);
    r[i] = table ? table[i].red : linear;
    g[i] = table ? table[i].green : linear;
    b[i] = table ? table[i].blue : linear;
  }
  fixture_table[request->crtc - CRTC] = request->lut;
  fixture_gamma(request->crtc, carried, r, g, b, SIZE);
  return carried ? fixture_flip(fd, request->crtc, request->fb, DRM_MODE_PAGE_FLIP_EVENT, data, false) : 0;
}

// Only for the frame that was just refused with its table.
int fixture_busy(void) {
  bool asked = at_work;
  at_work = false;
  return asked ? refusal("REDIWM_TEST_REFUSE_FLIP") : 0;
}
