// Resolve touchscreen mappings against value-only logical boxes, with a fake
// libinput device lifetime. No compositor, Wayland socket or display device.
#include <assert.h>
#include <libinput.h>
#include <stdio.h>
#include <string.h>
#include "desktop.h"
#include "direct_touch.h"

struct libinput_device {
  const char *id, *reported;
  unsigned refs;
};

struct libinput_device *libinput_device_ref(struct libinput_device *device) {
  device->refs++;
  return device;
}

struct libinput_device *libinput_device_unref(struct libinput_device *device) {
  assert(device->refs);
  device->refs--;
  return NULL;
}

static void info(void *context, void *raw, struct touch_info *result) {
  (void)context;
  struct libinput_device *device = raw;
  *result = (struct touch_info){0};
  if (device->id) snprintf(result->id, sizeof result->id, "%s", device->id);
  if (device->reported) {
    result->reported = true;
    snprintf(result->reported_output, sizeof result->reported_output, "%s", device->reported);
  }
}

static const char *chosen_output = "DP-1";
static bool configured(void *context, const char *id, char *name, size_t capacity) {
  (void)context;
  if (strcmp(id, "touch-v1:chosen")) return false;
  if (!chosen_output) return false;
  snprintf(name, capacity, "%s", chosen_output);
  return true;
}

static void expect(struct touch_mapping mapping, struct rediwm_snap box, bool output) {
  assert(mapping.output == output);
  assert(mapping.box.x == box.x && mapping.box.y == box.y &&
         mapping.box.width == box.width && mapping.box.height == box.height);
}

int main(void) {
  struct server server = {.head_count = 3, .logical = {-160, -120, 680, 360}};
  server.heads[0].box = (struct rediwm_snap){0, 0, 320, 240};
  server.heads[1].box = (struct rediwm_snap){320, 0, 200, 120};
  server.heads[2].box = (struct rediwm_snap){-160, -120, 160, 120};
  strcpy(server.heads[0].mode.name, "HDMI-A-1");
  strcpy(server.heads[1].mode.name, "eDP-1");
  strcpy(server.heads[2].mode.name, "DP-1");
  struct touch_mapping mapping;
  assert(direct_touch_select(server.heads, 3, server.logical, false, "", false, "", &mapping));
  expect(mapping, server.heads[1].box, true);
  assert(direct_touch_select(server.heads, 3, server.logical, false, "", true, "HDMI-A-1", &mapping));
  expect(mapping, server.heads[0].box, true);
  assert(direct_touch_select(server.heads, 3, server.logical, false, "", true, "missing", &mapping));
  expect(mapping, server.logical, false);
  assert(direct_touch_select(server.heads, 1, server.heads[0].box, false, "", false, "", &mapping));
  expect(mapping, server.heads[0].box, false);
  assert(!direct_touch_select(server.heads, 3, server.logical, true, "", false, "", &mapping));
  assert(direct_touch_select(server.heads, 3, server.logical, true, "DP-1", true, "HDMI-A-1", &mapping));
  expect(mapping, server.heads[2].box, true);
  double x, y;
  direct_touch_position(&mapping, 80, 60, &x, &y);
  assert(x == -80 && y == -60);
  direct_touch_position(&mapping, 160, 120, &x, &y);
  assert(x == -1 && y == -1); // Adjacent connector starts at zero.
  assert(!direct_touch_select(server.heads, 2, server.logical, true, "DP-1", true, "HDMI-A-1", &mapping));
  assert(!direct_touch_select(server.heads, 0, server.logical, false, "", false, "", &mapping));

  // A nonsquare, negative-origin output and asymmetric physical point.
  // Values are independent of the production UV helper. Even transforms
  // keep physical dimensions; odd transforms swap them.
  const struct {
    enum wl_output_transform transform;
    double x, y;
  } rotation[] = {
      {WL_OUTPUT_TRANSFORM_NORMAL, -120, -30},
      {WL_OUTPUT_TRANSFORM_90, -120, -90},
      {WL_OUTPUT_TRANSFORM_180, -40, -90},
      {WL_OUTPUT_TRANSFORM_270, -40, -30},
      {WL_OUTPUT_TRANSFORM_FLIPPED, -40, -30},
      {WL_OUTPUT_TRANSFORM_FLIPPED_90, -40, -90},
      {WL_OUTPUT_TRANSFORM_FLIPPED_180, -120, -90},
      {WL_OUTPUT_TRANSFORM_FLIPPED_270, -120, -30},
  };
  for (unsigned i = 0; i < sizeof rotation / sizeof rotation[0]; i++) {
    server.heads[2].mode.transform = rotation[i].transform;
    assert(direct_touch_select(server.heads, 3, server.logical, true, "DP-1", false, "", &mapping));
    assert(mapping.transform == rotation[i].transform);
    const int w = direct_touch_input_width(&mapping), h = direct_touch_input_height(&mapping);
    assert(w == (i & 1 ? 120 : 160) && h == (i & 1 ? 160 : 120));
    direct_touch_position(&mapping, w / 4.0, h * 0.75, &x, &y);
    assert(x == rotation[i].x && y == rotation[i].y);
    direct_touch_position(&mapping, w, h, &x, &y);
    assert(x >= -160 && x <= -1 && y >= -120 && y <= -1);
  }
  server.heads[2].mode.transform = WL_OUTPUT_TRANSFORM_NORMAL;

  struct desktop_host host = {.touch_info = info, .touch_output = configured};
  struct direct_touches touches;
  direct_touches_init(&touches, &host);
  struct libinput_device chosen = {.id = "touch-v1:chosen", .reported = "HDMI-A-1"};
  struct libinput_device duplicate = {.id = chosen.id, .reported = "HDMI-A-1"};
  bool collision;
  assert(direct_touch_added(&touches, &chosen, &collision) && !collision);
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[2].box, true);
  server.head_count = 2; // Unavailable explicit target suspends this device.
  assert(!direct_touch_mapping(&touches, &chosen, &server, &mapping));
  server.head_count = 3; // Reappearance restores the wanted output.
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[2].box, true);

  assert(direct_touch_added(&touches, &duplicate, &collision) && collision);
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[0].box, true);
  assert(direct_touch_removed(&touches, &duplicate));
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[0].box, true);
  assert(direct_touch_removed(&touches, &chosen));
  assert(direct_touch_added(&touches, &chosen, &collision) && !collision);
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[2].box, true);

  // The host ends held contacts exactly when a saved assignment moves them.
  assert(!direct_touches_refresh(&touches));
  chosen_output = "absent";
  assert(direct_touches_refresh(&touches) && !direct_touches_refresh(&touches));
  assert(!direct_touch_mapping(&touches, &chosen, &server, &mapping));
  chosen_output = NULL;
  assert(direct_touches_refresh(&touches));
  assert(direct_touch_mapping(&touches, &chosen, &server, &mapping));
  expect(mapping, server.heads[0].box, true);
  direct_touches_finish(&touches);
  assert(wl_list_empty(&touches.devices) && !chosen.refs && !duplicate.refs);
  puts("Native touchscreen mapping passed: stored, reported, builtin, layout, suspended, collision, reconnect and all eight output transforms");
}
