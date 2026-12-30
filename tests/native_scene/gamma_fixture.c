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
#include <dlfcn.h>
#include <sys/file.h>
#include <unistd.h>

// The config worker unlocks once a display change is staged, and again once it
// is saved, each before the compositor hears of it. It waits here for as long
// as the test has a file with the word "staged" or "saved".
static bool held(void) {
  const char *path = getenv("REDIWM_TEST_HOLD_SAVE"), *config = getenv("REDIWM_CONFIG");
  FILE *file = path && config ? fopen(path, "r") : NULL;
  char word[16] = "", temporary[4096];
  if (!file) return false;
  if (fscanf(file, "%15s", word) != 1) *word = 0;
  fclose(file);
  snprintf(temporary, sizeof temporary, "%s.display-save.tmp", config);
  return !strcmp(word, access(temporary, F_OK) ? "saved" : "staged");
}
int flock(int fd, int operation) {
  static int (*real)(int, int);
  if (!real) real = (int (*)(int, int))dlsym(RTLD_NEXT, "flock");
  if (operation == LOCK_UN) for (int i = 0; i < 1000 && held(); i++) usleep(5000);
  return real(fd, operation);
}

void fixture_gamma(uint32_t crtc, bool carried, const uint16_t *r, const uint16_t *g, const uint16_t *b, uint32_t size);
int fixture_flip(int fd, uint32_t crtc, uint32_t fb, uint32_t flags, void *data);
bool fixture_revoked(void);
uint64_t fixture_table[2]; // GAMMA_LUT of each controller

void fixture_vrr(uint32_t crtc, bool on);

enum { CRTC = 41, CONNECTOR = 59, PLANE = 71, TYPE = 1, FB, LUT, LUT_SIZE, VRR, CAPABLE, EDID, KEYS, IDENTITY = 400, BLOBS = 500, SIZE = 1024 };
static const char *names[KEYS] = {NULL, "type", "FB_ID", "GAMMA_LUT", "GAMMA_LUT_SIZE", "VRR_ENABLED", "vrr_capable", "EDID"};
static bool vrr[2];
static struct drm_color_lut *blobs[8];
static bool at_work[2];
static bool settings_app(void) { return !strcmp(getenv("REDIWM_TEST_KMS_CASE"), "settings-app"); }

static int refusal(const char *name);

int drmSetClientCap(int fd, uint64_t cap, uint64_t value) {
  (void)fd;
  assert(value <= 1);
  // The other scenarios have a driver without atomic commits.
  if (cap == DRM_CLIENT_CAP_ATOMIC && settings_app() && !refusal("REDIWM_TEST_REFUSE_ATOMIC")) return 0;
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
  if (!settings_app()) return NULL;
  drmModeObjectProperties *props = calloc(1, sizeof *props);
  props->props = calloc(KEYS, sizeof *props->props);
  props->prop_values = calloc(KEYS, sizeof *props->prop_values);
#define PROPERTY(key, value) (props->prop_values[props->count_props] = (value), props->props[props->count_props++] = (key))
  if (type == DRM_MODE_OBJECT_PLANE) {
    PROPERTY(TYPE, DRM_PLANE_TYPE_PRIMARY);
    PROPERTY(FB, 0);
  } else if (type == DRM_MODE_OBJECT_CRTC) {
    PROPERTY(LUT, fixture_table[id - CRTC]);
    PROPERTY(LUT_SIZE, SIZE);
    PROPERTY(VRR, vrr[id - CRTC]);
  } else {
    assert(type == DRM_MODE_OBJECT_CONNECTOR);
    PROPERTY(CAPABLE, id == CONNECTOR); // only the first display
    PROPERTY(EDID, id == CONNECTOR ? IDENTITY : 0); // the second does not say
  }
  return props;
}

int drmModeObjectSetProperty(int fd, uint32_t id, uint32_t type, uint32_t key, uint64_t value) {
  (void)fd;
  assert(!fixture_revoked()); // nothing is asked of a card that is gone
  assert(type == DRM_MODE_OBJECT_CRTC && key == VRR && value <= 1 && value != vrr[id - CRTC]);
  vrr[id - CRTC] = value;
  fixture_vrr(id, value);
  return 0;
}

drmModePropertyRes *drmModeGetProperty(int fd, uint32_t key) {
  (void)fd;
  drmModePropertyRes *prop = calloc(1, sizeof *prop);
  prop->prop_id = key;
  strcpy(prop->name, names[key]);
  return prop;
}

drmModePropertyBlobRes *drmModeGetPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  assert(id == IDENTITY);
  drmModePropertyBlobRes *blob = calloc(1, sizeof *blob);
  blob->id = id;
  blob->length = 128;
  uint8_t *bytes = blob->data = calloc(1, blob->length);
  memcpy(bytes, "\x00\xff\xff\xff\xff\xff\xff\x00\x10\xac", 10); // DEL
  memcpy(bytes + 54, "\x00\x00\x00\xfc\x00" "Fixture 27\n  ", 18);
  memcpy(bytes + 72, "\x00\x00\x00\xff\x00" "SN42\n        ", 18);
  return blob;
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

struct _drmModeAtomicReq { uint32_t crtc, fb; uint64_t lut; bool colors, rate, vrr; };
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
    assert(!request->crtc || request->crtc == id);
    request->crtc = id;
    if (key == LUT) {
      request->colors = true;
      request->lut = value;
    } else {
      assert(key == VRR && value <= 1 && value != vrr[id - CRTC]);
      request->rate = true;
      request->vrr = value;
    }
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
  if (fixture_revoked()) return -EACCES;
  if (flags == DRM_MODE_ATOMIC_TEST_ONLY) {
    assert(request->fb && request->rate && !request->colors && !data);
    int error = refusal("REDIWM_TEST_REFUSE_VRR_TEST");
    at_work[request->crtc - CRTC] = error == EBUSY;
    return -error;
  }
  assert(request->colors || request->rate);
  bool carried = request->fb;
  assert(flags == (carried ? DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT : 0) && carried == !!data);
  int error = carried && request->colors ? refusal("REDIWM_TEST_REFUSE_COLOR") : 0;
  if (!error && carried && request->rate) error = refusal("REDIWM_TEST_REFUSE_VRR");
  at_work[request->crtc - CRTC] = error == EBUSY;
  if (error) return -error;
  if (request->rate) {
    vrr[request->crtc - CRTC] = request->vrr;
    fixture_vrr(request->crtc, request->vrr);
  }
  if (!request->colors) return fixture_flip(fd, request->crtc, request->fb, DRM_MODE_PAGE_FLIP_EVENT, data);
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
  return carried ? fixture_flip(fd, request->crtc, request->fb, DRM_MODE_PAGE_FLIP_EVENT, data) : 0;
}

// A flip that does not wait for the refresh. After "busy" the ordinary one is
// asked too, as for a table.
int fixture_async(uint32_t crtc);
int fixture_async(uint32_t crtc) {
  int error = refusal("REDIWM_TEST_REFUSE_ASYNC");
  at_work[crtc - CRTC] = error == EBUSY;
  return error;
}

// Only for the frame that was just refused with its table, until it is taken.
int fixture_busy(uint32_t crtc) {
  int error = at_work[crtc - CRTC] ? refusal("REDIWM_TEST_REFUSE_FLIP") : 0;
  at_work[crtc - CRTC] = error;
  return error;
}
