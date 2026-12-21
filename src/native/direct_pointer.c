// Apply the same persistent pointer preferences as the default backend.
// Device identity is independent of the current output and connection order.
#include <libinput.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "desktop.h"
#include "direct_pointer.h"

struct direct_pointer {
  struct wl_list link;
  struct libinput_device *device;
  struct pointer_info info;
  bool ambiguous;
};

void direct_pointers_init(struct direct_pointers *pointers, const struct desktop_host *host) {
  wl_list_init(&pointers->devices);
  pointers->host = host;
}

static void applied(enum libinput_config_status status, const char *setting) {
  if (status != LIBINPUT_CONFIG_STATUS_SUCCESS && status != LIBINPUT_CONFIG_STATUS_UNSUPPORTED)
    fprintf(stderr, "native input: could not apply pointer setting '%s'\n", setting);
}

static void apply(struct direct_pointers *pointers, struct direct_pointer *pointer) {
  struct libinput_device *device = pointer->device;
  const char *id = pointer->info.id[0] && !pointer->ambiguous ? pointer->info.id : NULL;
  struct pointer_settings settings;
  pointers->host->pointer_settings(pointers->host->context, id, pointer->info.touchpad, &settings);
  if (libinput_device_config_accel_is_available(device))
    applied(libinput_device_config_accel_set_speed(device, settings.speed), "pointer_speed");
  if (libinput_device_config_left_handed_is_available(device))
    applied(libinput_device_config_left_handed_set(device, settings.left_handed), "left_handed");
  if (libinput_device_config_scroll_has_natural_scroll(device))
    applied(libinput_device_config_scroll_set_natural_scroll_enabled(device, settings.natural_scroll), "natural_scroll");
  if (libinput_device_config_tap_get_finger_count(device) > 0) {
    applied(libinput_device_config_tap_set_enabled(device, settings.tap ?
        LIBINPUT_CONFIG_TAP_ENABLED : LIBINPUT_CONFIG_TAP_DISABLED), "tap_to_click");
    applied(libinput_device_config_tap_set_drag_enabled(device, settings.tap_drag ?
        LIBINPUT_CONFIG_DRAG_ENABLED : LIBINPUT_CONFIG_DRAG_DISABLED), "tap_drag");
  }
  if (libinput_device_config_dwt_is_available(device))
    applied(libinput_device_config_dwt_set_enabled(device, settings.disable_while_typing ?
        LIBINPUT_CONFIG_DWT_ENABLED : LIBINPUT_CONFIG_DWT_DISABLED), "disable_while_typing");
}

bool direct_pointer_added(struct direct_pointers *pointers, struct libinput_device *device) {
  struct direct_pointer *pointer = calloc(1, sizeof *pointer);
  if (!pointer) return false;
  pointer->device = libinput_device_ref(device);
  pointers->host->pointer_info(pointers->host->context, device, &pointer->info);
  pointer->info.id[sizeof pointer->info.id - 1] = 0;
  // A collision is ambiguous for the lifetime of each live peer. Restore
  // both to the defaults, even if one was already configured by its key.
  if (pointer->info.id[0]) {
    struct direct_pointer *other;
    wl_list_for_each(other, &pointers->devices, link) {
      if (strcmp(pointer->info.id, other->info.id)) continue;
      pointer->ambiguous = other->ambiguous = true;
      apply(pointers, other);
    }
  }
  wl_list_insert(&pointers->devices, &pointer->link);
  apply(pointers, pointer);
  return true;
}

static void release(struct direct_pointer *pointer) {
  wl_list_remove(&pointer->link);
  libinput_device_unref(pointer->device);
  free(pointer);
}

void direct_pointer_removed(struct direct_pointers *pointers, struct libinput_device *device) {
  struct direct_pointer *pointer, *next;
  wl_list_for_each_safe(pointer, next, &pointers->devices, link)
    if (pointer->device == device) return release(pointer);
}

void direct_pointers_finish(struct direct_pointers *pointers) {
  struct direct_pointer *pointer, *next;
  wl_list_for_each_safe(pointer, next, &pointers->devices, link) release(pointer);
}
