// Model the connector and atomic API only. Rendering uses real GBM images.
#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>

enum { CRTC = 41, CONNECTOR = 59, PLANE = 77, EDID = 81, METADATA, TIMING };
enum { TYPE = 1, FB, DISPLAY, HDR, COLOR, BPC, ROUTE, MODE, ACTIVE, LEFT, TOP, WIDTH, HEIGHT,
       SRC_X, SRC_Y, SRC_W, SRC_H, KEYS };
static const char *names[KEYS] = {NULL, "type", "FB_ID", "EDID", "HDR_OUTPUT_METADATA", "Colorspace", "max bpc",
    "CRTC_ID", "MODE_ID", "ACTIVE", "CRTC_X", "CRTC_Y", "CRTC_W", "CRTC_H", "SRC_X", "SRC_Y", "SRC_W", "SRC_H"};
static bool active, tested, rolled_back;
static drmModeModeInfo timing;

int drmSetClientCap(int fd, uint64_t cap, uint64_t value) {
  if (cap == DRM_CLIENT_CAP_ATOMIC && value == 1) return 0;
  int (*set)(int, uint64_t, uint64_t) = dlsym(RTLD_NEXT, "drmSetClientCap");
  return set(fd, cap, value);
}

drmModeObjectProperties *drmModeObjectGetProperties(int fd, uint32_t id, uint32_t type) {
  (void)fd;
  assert((id == CONNECTOR && type == DRM_MODE_OBJECT_CONNECTOR) || (id == PLANE && type == DRM_MODE_OBJECT_PLANE) ||
         (id == CRTC && type == DRM_MODE_OBJECT_CRTC));
  drmModeObjectProperties *props = calloc(1, sizeof *props);
  props->count_props = KEYS - 1;
  props->props = calloc(KEYS, sizeof *props->props);
  props->prop_values = calloc(KEYS, sizeof *props->prop_values);
  for (unsigned i = 1; i < KEYS; i++) props->props[i - 1] = i;
  props->prop_values[TYPE - 1] = DRM_PLANE_TYPE_PRIMARY;
  props->prop_values[DISPLAY - 1] = EDID;
  props->prop_values[BPC - 1] = 8;
  return props;
}

drmModePropertyRes *drmModeGetProperty(int fd, uint32_t key) {
  (void)fd;
  drmModePropertyRes *prop = calloc(1, sizeof *prop);
  prop->prop_id = key;
  strcpy(prop->name, names[key]);
  if (key == COLOR) {
    prop->count_enums = 1;
    prop->enums = calloc(1, sizeof *prop->enums);
    prop->enums->value = 9;
    strcpy(prop->enums->name, "BT2020_RGB");
  }
  return prop;
}

drmModePlaneRes *drmModeGetPlaneResources(int fd) {
  (void)fd;
  drmModePlaneRes *planes = calloc(1, sizeof *planes);
  planes->count_planes = 1;
  planes->planes = malloc(sizeof *planes->planes);
  *planes->planes = PLANE;
  return planes;
}

drmModePlane *drmModeGetPlane(int fd, uint32_t id) {
  (void)fd;
  assert(id == PLANE);
  drmModePlane *plane = calloc(1, sizeof *plane);
  plane->plane_id = id;
  plane->possible_crtcs = 1;
  plane->count_formats = 1;
  plane->formats = malloc(sizeof *plane->formats);
  *plane->formats = DRM_FORMAT_XRGB2101010;
  return plane;
}

drmModePropertyBlobRes *drmModeGetPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  assert(id == EDID);
  drmModePropertyBlobRes *blob = calloc(1, sizeof *blob);
  blob->length = 256;
  uint8_t *bytes = blob->data = calloc(1, blob->length);
  bytes[126] = 1;
  const uint8_t extension[] = {2, 3, 14, 0, 0xe3, 5, 0x80, 0, 0xe5, 6, 4, 1, 128, 96};
  memcpy(bytes + 128, extension, sizeof extension);
  return blob;
}

int drmModeCreatePropertyBlob(int fd, const void *data, size_t size, uint32_t *id) {
  (void)fd;
  if (size == sizeof timing) {
    memcpy(&timing, data, size);
    *id = TIMING;
  } else {
    assert(size == sizeof(struct hdr_output_metadata));
    const struct hdr_output_metadata *metadata = data;
    const struct hdr_metadata_infoframe *frame = &metadata->hdmi_metadata_type1;
    assert(frame->eotf == 2 && frame->max_display_mastering_luminance == 800 && frame->max_fall == 400);
    assert(frame->display_primaries[0].x == 35400 && frame->white_point.y == 16450);
    *id = METADATA;
  }
  return 0;
}

int drmModeDestroyPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  assert(!active && tested && (id == TIMING || id == METADATA));
  if (!strcmp(getenv("REDIWM_TEST_KMS_CASE"), "hdr-rollback")) assert(rolled_back);
  return 0;
}

struct _drmModeAtomicReq { uint64_t values[KEYS]; };
drmModeAtomicReq *drmModeAtomicAlloc(void) { return calloc(1, sizeof(drmModeAtomicReq)); }
void drmModeAtomicFree(drmModeAtomicReq *request) { free(request); }

int drmModeAtomicAddProperty(drmModeAtomicReq *request, uint32_t id, uint32_t key, uint64_t value) {
  assert(key < KEYS && (id == CONNECTOR || id == CRTC || id == PLANE));
  request->values[key] = value;
  return 0;
}

int drmModeAtomicCommit(int fd, drmModeAtomicReq *request, uint32_t flags, void *data) {
  uint64_t *values = request->values;
  bool refuse_flip = !strcmp(getenv("REDIWM_TEST_KMS_CASE"), "hdr-rollback");
  if (active && refuse_flip && !(flags & DRM_MODE_ATOMIC_ALLOW_MODESET)) return -EINVAL;
  if (flags & DRM_MODE_ATOMIC_ALLOW_MODESET) {
    if (values[HDR]) {
      assert(values[HDR] == METADATA && values[COLOR] == 9 && values[BPC] == 10);
      assert(values[ACTIVE] && values[MODE] == TIMING && values[ROUTE] == CRTC);
      assert(values[SRC_W] == (320 << 16) && values[HEIGHT] == 240);
    } else {
      assert(values[COLOR] == 0 && values[BPC] == 8);
    }
    if (flags & DRM_MODE_ATOMIC_TEST_ONLY) {
      tested = true;
      if (!strcmp(getenv("REDIWM_TEST_KMS_CASE"), "hdr-refused")) return -EINVAL;
      return 0;
    }
    assert(tested);
    if (active && data && refuse_flip) {
      assert(!values[HDR] && values[ACTIVE] && values[FB]);
      rolled_back = true;
    }
    active = values[HDR] != 0;
    if (!data) {
      uint32_t id = CONNECTOR;
      return drmModeSetCrtc(fd, CRTC, values[FB], 0, 0, active ? &id : NULL, active, active ? &timing : NULL);
    }
  }
  assert(data && (flags & DRM_MODE_PAGE_FLIP_EVENT) && (flags & DRM_MODE_ATOMIC_NONBLOCK));
  return drmModePageFlip(fd, CRTC, values[FB], DRM_MODE_PAGE_FLIP_EVENT, data);
}
