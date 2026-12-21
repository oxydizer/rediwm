// Resolve stable touchscreen assignments against the current logical output
// geometry. No configuration allocation or hardware query occurs on touch.
#include <libinput.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "desktop.h"
#include "direct_touch.h"
#include "../surface_transform.h"

struct direct_touch_device {
  struct wl_list link;
  struct libinput_device *device;
  struct touch_info info;
  char wanted[NATIVE_OUTPUT_NAME_CAPACITY];
  bool configured, ambiguous;
};

_Static_assert(sizeof ((struct output_mode *)0)->name == NATIVE_OUTPUT_NAME_CAPACITY,
    "native output names and touchscreen mapping storage must agree");

static bool builtin(const char *name) {
  return !strncmp(name, "eDP", 3) || !strncmp(name, "LVDS", 4) || !strncmp(name, "DSI", 3);
}

bool direct_touch_select(const struct output_head *heads, unsigned count, struct rediwm_snap layout,
                         bool configured, const char *wanted, bool reported, const char *backend,
                         struct touch_mapping *result) {
  if (!count) return false;
  const char *name = configured ? wanted : reported ? backend : NULL;
  for (unsigned i = 0; i < count; i++) {
    if (!(name ? name[0] && !strcmp(heads[i].mode.name, name) : builtin(heads[i].mode.name))) continue;
    struct rediwm_snap box = heads[i].box;
    if (box.width <= 0 || box.height <= 0) continue;
    *result = (struct touch_mapping){.box = box, .output = true, .transform = heads[i].mode.transform};
    return true;
  }
  if (configured || layout.width <= 0 || layout.height <= 0) return false;
  *result = (struct touch_mapping){.box = layout};
  return true;
}

void direct_touch_position(const struct touch_mapping *mapping, double local_x, double local_y,
                           double *x, double *y) {
  const struct rediwm_snap box = mapping->box;
  if (mapping->output && mapping->transform != WL_OUTPUT_TRANSFORM_NORMAL) {
    // This is exactly the destination-to-source transform used by scanout.
    // Normalize before swapping axes; the scale and logical origin do not
    // belong to the physical touch device.
    double u, v;
    if (surface_source_uv(mapping->transform,
        local_x / direct_touch_input_width(mapping),
        local_y / direct_touch_input_height(mapping), &u, &v)) {
      local_x = u * box.width;
      local_y = v * box.height;
    }
  }
  *x = box.x + local_x;
  *y = box.y + local_y;
  if (mapping->output) {
    // A point at the last edge of a mapped screen must not spill into
    // another connector with an adjacent logical rectangle.
    *x = fmax(box.x, fmin(*x, box.x + (double)box.width - 1));
    *y = fmax(box.y, fmin(*y, box.y + (double)box.height - 1));
  }
}

void direct_touches_init(struct direct_touches *touches, const struct desktop_host *host) {
  wl_list_init(&touches->devices);
  touches->host = host;
}

static void resolve(struct direct_touches *touches, struct direct_touch_device *touch) {
  memset(touch->wanted, 0, sizeof touch->wanted);
  touch->configured = !touch->ambiguous && touch->info.id[0] &&
      touches->host->touch_output(touches->host->context, touch->info.id, touch->wanted, sizeof touch->wanted);
  touch->wanted[sizeof touch->wanted - 1] = 0;
}

bool direct_touch_added(struct direct_touches *touches, struct libinput_device *device, bool *collision) {
  struct direct_touch_device *touch = calloc(1, sizeof *touch);
  if (!touch) return false;
  touch->device = libinput_device_ref(device);
  touches->host->touch_info(touches->host->context, device, &touch->info);
  touch->info.id[sizeof touch->info.id - 1] = 0;
  touch->info.reported_output[sizeof touch->info.reported_output - 1] = 0;
  *collision = false;
  if (touch->info.id[0]) {
    struct direct_touch_device *other;
    wl_list_for_each(other, &touches->devices, link) {
      if (strcmp(touch->info.id, other->info.id)) continue;
      *collision = true;
      touch->ambiguous = other->ambiguous = true;
      resolve(touches, other);
    }
  }
  wl_list_insert(&touches->devices, &touch->link);
  resolve(touches, touch);
  return true;
}

static void release(struct direct_touch_device *touch) {
  wl_list_remove(&touch->link);
  libinput_device_unref(touch->device);
  free(touch);
}

bool direct_touch_removed(struct direct_touches *touches, struct libinput_device *device) {
  struct direct_touch_device *touch, *next;
  wl_list_for_each_safe(touch, next, &touches->devices, link) {
    if (touch->device != device) continue;
    release(touch);
    return true;
  }
  return false;
}

void direct_touches_finish(struct direct_touches *touches) {
  struct direct_touch_device *touch, *next;
  wl_list_for_each_safe(touch, next, &touches->devices, link) release(touch);
}

bool direct_touch_mapping(struct direct_touches *touches, struct libinput_device *device,
                          const struct server *server, struct touch_mapping *result) {
  struct direct_touch_device *touch;
  wl_list_for_each(touch, &touches->devices, link) {
    if (touch->device != device) continue;
    return direct_touch_select(server->heads, server->head_count, server->logical,
        touch->configured, touch->wanted, touch->info.reported, touch->info.reported_output, result);
  }
  return false;
}
