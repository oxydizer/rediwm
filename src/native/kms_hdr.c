// The first atomic transaction tests the actual 10-bit framebuffer,
// mode, routing and connector metadata together. Restore the previous
// connector settings before releasing the seat or falling back to SDR.
#include <drm_fourcc.h>
#include <stdlib.h>
#include <string.h>
#include <xf86drm.h>
#include "kms_hdr.h"

extern bool native_hdr_limits(const uint8_t *, size_t, struct hdr_limits *);

struct kms_hdr {
  int fd;
  struct kms_path path;
  uint32_t plane, fb_property, metadata, mode;
  uint64_t bt2020, old_color, old_bpc;
  bool active;
};

static uint32_t property(int fd, uint32_t id, uint32_t type, const char *name,
                         uint64_t *current, const char *choice, uint64_t *value) {
  drmModeObjectProperties *props = drmModeObjectGetProperties(fd, id, type);
  if (!props) return 0;
  uint32_t result = 0;
  for (uint32_t i = 0; i < props->count_props && !result; i++) {
    drmModePropertyRes *entry = drmModeGetProperty(fd, props->props[i]);
    if (!entry) continue;
    if (!strcmp(entry->name, name)) {
      if (current) *current = props->prop_values[i];
      if (!choice) result = entry->prop_id;
      else for (int j = 0; j < entry->count_enums; j++) {
        if (strcmp(entry->enums[j].name, choice)) continue;
        *value = entry->enums[j].value;
        result = entry->prop_id;
        break;
      }
    }
    drmModeFreeProperty(entry);
  }
  drmModeFreeObjectProperties(props);
  return result;
}

static uint32_t primary_plane(int fd, const struct kms_path *path) {
  drmModePlaneRes *planes = drmModeGetPlaneResources(fd);
  if (!planes) return 0;
  uint32_t id = 0;
  for (uint32_t i = 0; i < planes->count_planes && !id; i++) {
    drmModePlane *plane = drmModeGetPlane(fd, planes->planes[i]);
    if (!plane) continue;
    uint64_t type;
    if (!plane->crtc_id && (plane->possible_crtcs & (1u << path->crtc_index)) &&
        property(fd, plane->plane_id, DRM_MODE_OBJECT_PLANE, "type", &type, NULL, NULL) &&
        type == DRM_PLANE_TYPE_PRIMARY)
      for (uint32_t j = 0; j < plane->count_formats; j++)
        if (plane->formats[j] == DRM_FORMAT_XRGB2101010) id = plane->plane_id;
    drmModeFreePlane(plane);
  }
  drmModeFreePlaneResources(planes);
  return id;
}

struct kms_hdr *kms_hdr_create(int fd, const struct kms_path *path, struct hdr_limits *limits) {
  if (!path->hdr_white || path->mode.transform || drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1)) return NULL;
  uint32_t connector = path->connector;
  uint64_t edid, previous;
  if (!property(fd, connector, DRM_MODE_OBJECT_CONNECTOR, "EDID", &edid, NULL, NULL) || !edid ||
      !property(fd, connector, DRM_MODE_OBJECT_CONNECTOR, "HDR_OUTPUT_METADATA", &previous, NULL, NULL) ||
      previous) return NULL;
  drmModePropertyBlobRes *blob = drmModeGetPropertyBlob(fd, edid);
  if (!blob) return NULL;
  limits->white = path->hdr_white;
  bool supported = native_hdr_limits(blob->data, blob->length, limits);
  drmModeFreePropertyBlob(blob);
  if (!supported) return NULL;

  struct kms_hdr *hdr = calloc(1, sizeof *hdr);
  if (!hdr) return NULL;
  hdr->fd = fd;
  hdr->path = *path;
  hdr->plane = primary_plane(fd, path);
  if (!hdr->plane) goto failed;
  hdr->fb_property = property(fd, hdr->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", NULL, NULL, NULL);
  if (!hdr->fb_property ||
      !property(fd, connector, DRM_MODE_OBJECT_CONNECTOR, "Colorspace", &hdr->old_color,
                "BT2020_RGB", &hdr->bt2020) ||
      !property(fd, connector, DRM_MODE_OBJECT_CONNECTOR, "max bpc", &hdr->old_bpc, NULL, NULL)) goto failed;
  // CTA type 1 uses 1/50000 chromaticities, whole nits for maximum
  // luminance and 1/10000 nit for minimum luminance.
  enum { st2084 = 2 };
  struct hdr_output_metadata metadata = {.hdmi_metadata_type1 = {
      .eotf = st2084, .display_primaries = {{35400, 14600}, {8500, 39850}, {6550, 2300}},
      .white_point = {15635, 16450}, .max_display_mastering_luminance = limits->peak,
      .min_display_mastering_luminance = limits->minimum, .max_fall = limits->average}};
  if (drmModeCreatePropertyBlob(fd, &metadata, sizeof metadata, &hdr->metadata) ||
      drmModeCreatePropertyBlob(fd, &path->timing, sizeof path->timing, &hdr->mode)) goto failed;
  return hdr;
failed:
  kms_hdr_destroy(hdr);
  return NULL;
}

static bool add(struct kms_hdr *hdr, drmModeAtomicReq *request, uint32_t id, uint32_t type,
                const char *name, uint64_t value) {
  uint32_t key = property(hdr->fd, id, type, name, NULL, NULL, NULL);
  return key && drmModeAtomicAddProperty(request, id, key, value) >= 0;
}

static bool configure(struct kms_hdr *hdr, drmModeAtomicReq *request, bool pq, bool enabled) {
  const struct kms_path *path = &hdr->path;
  const uint32_t connector = DRM_MODE_OBJECT_CONNECTOR, crtc = DRM_MODE_OBJECT_CRTC, plane = DRM_MODE_OBJECT_PLANE;
  uint64_t width = path->mode.width, height = path->mode.height;
  if (!add(hdr, request, path->connector, connector, "CRTC_ID", enabled ? path->crtc : 0) ||
      !add(hdr, request, path->connector, connector, "HDR_OUTPUT_METADATA", pq ? hdr->metadata : 0) ||
      !add(hdr, request, path->connector, connector, "Colorspace", pq ? hdr->bt2020 : hdr->old_color) ||
      !add(hdr, request, path->connector, connector, "max bpc", pq ? 10 : hdr->old_bpc) ||
      !add(hdr, request, path->crtc, crtc, "MODE_ID", enabled ? hdr->mode : 0) ||
      !add(hdr, request, path->crtc, crtc, "ACTIVE", enabled) ||
      !add(hdr, request, hdr->plane, plane, "CRTC_ID", enabled ? path->crtc : 0)) return false;
  if (!enabled) return true;
  return add(hdr, request, hdr->plane, plane, "SRC_X", 0) &&
      add(hdr, request, hdr->plane, plane, "SRC_Y", 0) &&
      add(hdr, request, hdr->plane, plane, "SRC_W", width << 16) &&
      add(hdr, request, hdr->plane, plane, "SRC_H", height << 16) &&
      add(hdr, request, hdr->plane, plane, "CRTC_X", 0) &&
      add(hdr, request, hdr->plane, plane, "CRTC_Y", 0) &&
      add(hdr, request, hdr->plane, plane, "CRTC_W", width) &&
      add(hdr, request, hdr->plane, plane, "CRTC_H", height);
}

static bool commit(struct kms_hdr *hdr, uint32_t fb, bool pq, void *cookie) {
  drmModeAtomicReq *request = drmModeAtomicAlloc();
  if (!request) return false;
  bool ok = drmModeAtomicAddProperty(request, hdr->plane, hdr->fb_property, fb) >= 0;
  uint32_t flags = 0;
  if (pq != hdr->active) {
    flags = DRM_MODE_ATOMIC_ALLOW_MODESET;
    ok = ok && configure(hdr, request, pq, fb != 0) &&
        !drmModeAtomicCommit(hdr->fd, request, flags | DRM_MODE_ATOMIC_TEST_ONLY, NULL);
  }
  if (cookie) flags |= DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT;
  ok = ok && !drmModeAtomicCommit(hdr->fd, request, flags, cookie);
  drmModeAtomicFree(request);
  if (ok) hdr->active = pq;
  return ok;
}

bool kms_hdr_submit(struct kms_hdr *hdr, uint32_t fb, void *page_flip) {
  return commit(hdr, fb, true, page_flip);
}

bool kms_hdr_restore(struct kms_hdr *hdr, uint32_t sdr_fb, void *page_flip) {
  return !hdr->active || commit(hdr, sdr_fb, false, page_flip);
}

void kms_hdr_destroy(struct kms_hdr *hdr) {
  if (!hdr) return;
  if (hdr->metadata) drmModeDestroyPropertyBlob(hdr->fd, hdr->metadata);
  if (hdr->mode) drmModeDestroyPropertyBlob(hdr->fd, hdr->mode);
  free(hdr);
}
