// Map each connected output to a distinct inactive display controller.
// possible_crtcs bits refer to the indices in drmModeRes, not object IDs.
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include "desktop.h"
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

// Match only timings the connector advertised. Without an explicit rate
// prefer the fastest matching mode, as in output/modes.zig.
static bool choose(struct kms_path *path, const drmModeConnector *connector, const struct monitor_settings *settings) {
  const drmModeModeInfo *fallback = NULL, *requested = NULL;
  for (int i = 0; i < connector->count_modes; i++) {
    const drmModeModeInfo *mode = &connector->modes[i];
    if (!mode->hdisplay || mode->hdisplay > MAX_SIDE || !mode->vdisplay || mode->vdisplay > MAX_SIDE ||
        !mode->clock || !mode->htotal || !mode->vtotal) continue;
    if (!fallback || (!(fallback->type & DRM_MODE_TYPE_PREFERRED) && (mode->type & DRM_MODE_TYPE_PREFERRED)))
      fallback = mode;
    if (mode->hdisplay != settings->width || mode->vdisplay != settings->height) continue;
    int rate = refresh_mhz(mode);
    if (settings->refresh_mhz && settings->refresh_mhz != rate) continue;
    if (!requested || rate > refresh_mhz(requested)) requested = mode;
  }
  const drmModeModeInfo *mode = requested ? requested : fallback;
  if (!mode) return false;
  path->timing = *mode;
  path->mode.width = mode->hdisplay;
  path->mode.height = mode->vdisplay;
  path->mode.refresh_mhz = refresh_mhz(mode);
  return true;
}

int kms_discover(int fd, bool require_idle, const struct desktop_host *host, struct kms_path paths[MAX_HEADS]) {
  drmModeRes *resources = drmModeGetResources(fd);
  if (!resources) return -1;
  unsigned count = 0, primary = MAX_HEADS;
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
    struct output_mode mode = {.identity = connector->connector_id,
        .physical_width = connector->mmWidth, .physical_height = connector->mmHeight};
    const char *type = drmModeGetConnectorTypeName(connector->connector_type);
    if (type && connector->connector_type_id)
      snprintf(mode.name, sizeof mode.name, "%s-%u", type, connector->connector_type_id);
    output_name(&mode, i);
    struct monitor_settings settings;
    host->monitor_settings(host->context, mode.name, &settings);
    if (!settings.enabled) {
      drmModeFreeConnector(connector);
      continue;
    }
    mode.transform = settings.transform;
    mode.positioned = settings.positioned;
    mode.x = settings.x;
    mode.y = settings.y;
    struct kms_path path = {.mode = mode, .connector = connector->connector_id, .hdr_white = settings.hdr_white};
    if (count == MAX_HEADS || !choose(&path, connector, &settings)) {
      drmModeFreeConnector(connector);
      goto failed;
    }
    path.mode.scale = host->output_scale(host->context, mode.name, path.mode.width, path.mode.height,
                                         mode.physical_width, mode.physical_height);
    if (settings.primary && primary == MAX_HEADS) primary = count;
    paths[count] = path;
    routing.possible[count] = drmModeConnectorGetPossibleCrtcs(fd, connector) & available;
    drmModeFreeConnector(connector);
    uint32_t seen = 0;
    if (!assign(&routing, count, &seen)) goto failed;
    count++;
  }
  for (int i = 0; i < resources->count_crtcs; i++)
    if (routing.owner[i] >= 0) {
      paths[routing.owner[i]].crtc = resources->crtcs[i];
      paths[routing.owner[i]].crtc_index = i;
    }
  // Keep the matching graph indexed by connector until assignment is
  // complete. The first head owns the native taskbar and local prompt.
  if (primary && primary < count) {
    struct kms_path first = paths[primary];
    memmove(&paths[1], paths, primary * sizeof *paths);
    paths[0] = first;
  }
  drmModeFreeResources(resources);
  return count;
failed:
  drmModeFreeResources(resources);
  return -1;
}
