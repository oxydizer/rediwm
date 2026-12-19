// Map each connected output to a distinct inactive display controller.
// possible_crtcs bits refer to the indices in drmModeRes, not object IDs.
#include <limits.h>
#include <stdio.h>
#include "kms_connectors.h"
#include "server.h"

enum { MAX_CRTCS = sizeof(uint32_t) * CHAR_BIT };

struct routing {
  uint32_t possible[MAX_HEADS];
  int owner[MAX_CRTCS];
};

static bool assign(struct routing *routing, int output, uint32_t *seen) {
  for (unsigned i = 0; i < MAX_CRTCS; i++) {
    uint32_t bit = 1u << i;
    if (!(routing->possible[output] & bit) || (*seen & bit)) continue;
    *seen |= bit;
    int previous = routing->owner[i];
    if (previous >= 0 && !assign(routing, previous, seen)) continue;
    routing->owner[i] = output;
    return true;
  }
  return false;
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

static bool choose(struct kms_path *path, const drmModeConnector *connector) {
  bool found = false;
  for (int i = 0; i < connector->count_modes; i++) {
    drmModeModeInfo mode = connector->modes[i];
    if (!mode.hdisplay || mode.hdisplay > MAX_SIDE || !mode.vdisplay || mode.vdisplay > MAX_SIDE ||
        !mode.clock || !mode.htotal || !mode.vtotal) continue;
    if (found && !(mode.type & DRM_MODE_TYPE_PREFERRED)) continue;
    path->timing = mode;
    path->mode = (struct output_mode){.width = mode.hdisplay, .height = mode.vdisplay,
        .refresh_mhz = refresh_mhz(&mode), .physical_width = connector->mmWidth, .physical_height = connector->mmHeight};
    found = true;
    if (mode.type & DRM_MODE_TYPE_PREFERRED) break;
  }
  return found;
}

int kms_discover(int fd, bool require_idle, struct kms_path paths[MAX_HEADS]) {
  drmModeRes *resources = drmModeGetResources(fd);
  if (!resources) return -1;
  unsigned count = 0;
  struct routing routing = {0};
  if (resources->count_crtcs <= 0 || resources->count_crtcs > MAX_CRTCS) goto failed;
  uint32_t available = 0;
  for (int i = 0; i < resources->count_crtcs; i++) {
    drmModeCrtc *crtc = drmModeGetCrtc(fd, resources->crtcs[i]);
    if (!crtc) goto failed;
    bool idle = !crtc->mode_valid && !crtc->buffer_id;
    drmModeFreeCrtc(crtc);
    if (require_idle && !idle) goto failed;
    available |= 1u << i;
    routing.owner[i] = -1;
  }
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnector(fd, resources->connectors[i]);
    if (!connector) goto failed;
    if (connector->connection != DRM_MODE_CONNECTED) {
      drmModeFreeConnector(connector);
      continue;
    }
    if (count == MAX_HEADS || !choose(&paths[count], connector)) {
      drmModeFreeConnector(connector);
      goto failed;
    }
    paths[count].connector = connector->connector_id;
    paths[count].mode.identity = connector->connector_id;
    const char *type = drmModeGetConnectorTypeName(connector->connector_type);
    if (type && connector->connector_type_id)
      snprintf(paths[count].mode.name, sizeof paths[count].mode.name, "%s-%u", type, connector->connector_type_id);
    routing.possible[count] = drmModeConnectorGetPossibleCrtcs(fd, connector) & available;
    drmModeFreeConnector(connector);
    uint32_t seen = 0;
    if (!assign(&routing, count, &seen)) goto failed;
    count++;
  }
  for (int i = 0; i < resources->count_crtcs; i++)
    if (routing.owner[i] >= 0) paths[routing.owner[i]].crtc = resources->crtcs[i];
  drmModeFreeResources(resources);
  return count;
failed:
  drmModeFreeResources(resources);
  return -1;
}
